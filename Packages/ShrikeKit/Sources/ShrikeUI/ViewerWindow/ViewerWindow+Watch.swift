//
//  ViewerWindow+Watch.swift
//  ShrikeUI
//
//  File watching in the viewer. The displayed item's
//  folder is watched with `FolderWatcher` (batched, 200 ms debounce) and
//  held by `watcherScope`, so this window's own trash / move / rename /
//  save / rotate are ignored for 1-2 s here and in the paired Browser's
//  watcher (both are updated explicitly). Any other window's watcher
//  still reports them, so a second Browser refreshes its thumbnail.
//
//  * Added: inserted in name order; the displayed item does not change.
//  * Removed: leaves the list with no toast and no undo; when it was the
//    displayed item, the next one shows and the toast "“x.jpg” was
//    moved or deleted." appears (by Finder, another app, or another
//    Shrike window). While it is edited it stays, until the edit ends.
//  * Renamed: keeps its place and its marks; the title updates.
//  * Modified: decode and thumbnail caches are evicted, then the
//    displayed image is redrawn without resetting zoom or pan.
//  * The folder itself gone: the empty state "“Italy 2026” is no longer
//    available."
//

import AppKit
import ShrikeCore
import ShrikeIO
import ShrikeRendering

extension ViewerWindow {

    /// Test seam: a test that writes its own photos into a folder turns the
    /// watcher off. File-system events for those writes arrive late (more
    /// so under load) and would redraw the shown photo, a second paint
    /// the test did not ask for.
    static var watchFoldersForTesting = true
    var watchesFolderForTesting: Bool { Self.watchFoldersForTesting }

    /// Watches the folder of `url` (no-op when it is already watched).
    func watchFolder(of url: URL) {
        guard url.isFileURL, watchesFolderForTesting else { return }
        let folder = url.deletingLastPathComponent().standardizedFileURL
        guard folder.path != watchedFolderPath else { return }
        stopWatching()
        contentRoot.toastHost.showsAnotherFolder()
        missed = []
        watchedFolderPath = folder.path
        guard let watcher = try? FolderWatcher(folder: folder) else { return }
        FolderWatcherRegistry.shared.register(watcher)
        folderWatcher = watcher
        folderWatchTask = Task { @MainActor [weak self] in
            for await change in watcher.changes {
                guard let self else { return }
                self.handleFolderChange(change, in: watcher.folder)
            }
        }
    }

    func stopWatching() {
        folderWatchTask?.cancel()
        folderWatchTask = nil
        if let watcher = folderWatcher {
            watcher.stop()
            FolderWatcherRegistry.shared.unregister(watcher)
        }
        folderWatcher = nil
        watchedFolderPath = nil
    }

    /// One batch of outside changes to `folder`.
    func handleFolderChange(_ change: FolderChange, in folder: URL) {
        guard let watched = watchedFolderPath,
              GroupList.canonical(URL(fileURLWithPath: watched)) == GroupList.canonical(folder) else { return }
        if change.folderEvent != nil {
            if contentRoot.isEditModeActive { stopWatching() } else { showFolderGone(folder) }
            return
        }
        guard !change.isEmpty else { return }

        refreshTags(for: change.modified.filter { list.index(of: $0) != nil })

        // The removed ones first: their names can be new names of others.
        if !(change.removed.isEmpty && change.renamed.isEmpty) { leavings &+= 1 }
        var listChanged = false
        let removedDisplayed = applyRemovals(change.removed, changed: &listChanged)
        var names: [String: URL] = [:]
        for rename in change.renamed { names[GroupList.canonical(rename.from)] = rename.to }
        if applyRenames(names) { listChanged = true }

        if let (index, group) = removedDisplayed {
            showAfterRemoval(at: index, folder: folder)
            contentRoot.toast(ToastContent(Self.goneCopy(group)))
        } else if listChanged {
            syncListKeepingDisplayed(names)
        }

        // A photo that was told as added, but was not there under its name when
        // the folder was read (a swap in two steps): now it is.
        let isThere = change.modified.contains { missed.contains(GroupList.canonical($0)) }
        for url in change.added where ImageFormat(url: url) != nil { missed.insert(GroupList.canonical(url)) }
        // Renamed, and in no group: a download that is complete, or what an earlier rename left without its
        // photo. Not any photo: the window can be open on some of the folder only.
        let isLoose = change.renamed.contains {
            ImageFormat.isFolderScanCandidate($0.to) && list.index(of: $0.to) == nil && (hasLooseFile || !ImageFormat.isFolderScanCandidate($0.from))
        }
        if !change.added.isEmpty || isThere || isLoose { insertAddedFiles(in: folder) }
        reportedAt = .now
        settle(change.modified)
    }

    /// The edit has ended. A photo that left its folder meanwhile stayed, with its
    /// edits: it could come back. When it did not, it goes now.
    func letGoIfGone() {
        guard let url = displayedItem?.group.primary else { return }
        Task { @MainActor [weak self] in
            // First the window closes, or goes where the user wants to go.
            await self?.editExitTask?.value
            _ = await self?.navCoalescer.waitUntilIdle(timeout: .seconds(9))
            let isThere = await RealFile.exists(url)
            guard let self, !self.didTearDown else { return }
            if self.watchedFolderPath == nil { self.watchFolder(of: url) }   // the folder was gone, too
            guard !isThere else { return }
            let folder = url.deletingLastPathComponent()
            var change = FolderChange(removed: [url])
            if !RealFile.isThere(folder) { change.folderEvent = .deleted }
            self.handleFolderChange(change, in: folder)
        }
    }

    /// The navigation came to rest on a picture that was read ahead, before the
    /// last report.
    func settleIfReadBeforeReport() {
        guard !isSettling, let reportedAt, contentRoot.pictureReadAt.moment < reportedAt else { return }
        settle([])
    }

    /// After each report: the window's name, its picture and the cursor agree
    /// again. No matter of timing: the picture knows from which content of the
    /// file it was read, and one of an older content is drawn again. Until then
    /// a turn is refused (`OrientationWrites.Seen`).
    func settle(_ modified: [URL]) {
        settleRun &+= 1
        isSettling = true
        let run = settleRun
        let services = self.services, cache = services.thumbnailCache, queue = navigation.decodeQueue, navigations = navCoalescer
        #if DEBUG
        reportsInWorkForTesting += 1
        #endif
        Task { @MainActor [weak self] in
            #if DEBUG
            defer { self?.reportsInWorkForTesting -= 1 }
            #endif
            defer { if let self, self.settleRun == run { self.isSettling = false } }
            // A rating, flag or tag write is an extended attribute and is
            // reported too; only a file whose content changed loses its
            // decoded image and thumbnail.
            for url in await queue.evictIfContentChanged(urls: modified) { await cache.evictIfContentChanged(url: url) }
            for url in modified where url != self?.displayedItem?.shownURL { self?.headerPixelSizes[url] = nil }
            await self?.contentRoot.reloadChangedFilmstripThumbnails(services)
            // A file that changes all the time is drawn again with its next report.
            var tries = 0
            while tries < 3 {
                let isIdle = await navigations.waitUntilIdle(timeout: .seconds(5))
                // A later report does the rest.
                guard let self, !self.didTearDown, self.settleRun == run, let item = self.displayedItem else { return }
                guard isIdle else { continue }
                let isEditing = self.contentRoot.isEditModeActive, cursor = self.intent.currentIndex
                // The photo that was asked for, whose reading the report cancelled.
                if !isEditing, cursor != item.listIndex || !(self.contentRoot.imageView.showsPhotoNotStandIn || self.contentRoot.isShowingDecodeError) {
                    tries += 1
                    // Not `jump`: the cursor stays, and a swipe goes on.
                    self.coalesceNav { [weak self] in await self?.navigate(to: cursor) }
                    continue
                }
                let picture = self.contentRoot.pictureReadAt, now = await RealFile.read(item.shownURL)
                guard self.navCoalescer.isIdle, self.displayedItem == item, self.contentRoot.pictureReadAt == picture else { continue }
                // Gone: its own report says so.
                guard now.stamp != nil, picture.stamp != nil else { return }
                if now.stamp == picture.stamp { return self.refreshOldSize(of: item.shownURL, now.stamp) }
                // A turn that waits comes first: written, or refused and taken
                // back on the screen.
                if self.pendingOrientation != nil || self.orientationWritesInFlight > 0 {
                    self.flushPendingOrientation()
                    await self.orientationWriteChain?.value
                    continue
                }
                tries += 1
                // The info panel's file rows (size, dimensions, dates) follow the
                // file, also while edit mode keeps its own pixels.
                self.contentRoot.reloadInspectorFile()
                if isEditing { return }
                await self.redrawDisplayedKeepingViewNow()
                // It can't be read any more, and the old picture is not it. (Not
                // when something else came in between, or the file has just moved:
                // then once more.)
                let isThere = await RealFile.read(item.shownURL).stamp == now.stamp
                if isThere, self.settleRun == run, !self.didTearDown, self.navCoalescer.isIdle, !self.contentRoot.isEditModeActive,
                   self.displayedItem == item, self.contentRoot.pictureReadAt == picture {
                    self.contentRoot.pictureReadAt = now
                    self.showContextualDecodeError(index: item.listIndex)
                }
            }
        }
    }

    /// A navigation can have read the new file before its report came; the size in the title and
    /// the panel can still be those of the old one. Not with a turn that is on the screen and
    /// not in the file: that size is the turned one. An edit has its own title.
    private func refreshOldSize(of url: URL, _ now: FileContentStamp?) {
        guard sizeReadOf != now, !contentRoot.isEditModeActive, pendingOrientation == nil, orientationWritesInFlight == 0, viewOnlyTurnedURLs.isEmpty else { return }
        headerPixelSizes[url] = nil
        contentRoot.reloadInspectorFile()
        updateTitle()
    }

    /// "“DSC_0042.jpg” was moved or deleted."
    static func goneCopy(_ group: ImageGroup) -> String {
        "“\(group.displayName)” was moved or deleted."
    }

    // MARK: - List changes

    /// Renames keep the item's place; marks follow the new URL. `names`: the new
    /// name by the old one. All at once: a name in it can be old and new, when
    /// every photo moves on by one or two of them swap. A RAW or sidecar that keeps its
    /// name is no part of the photo any more: Delete must not take it. The RAW is a photo of
    /// its own from then on: the folder is read for it.
    func applyRenames(_ names: [String: URL]) -> Bool {
        var places: Set<Int> = []
        for old in names.keys { if let index = list.index(of: URL(fileURLWithPath: old)) { places.insert(index) } }
        guard let first = places.first else { return false }
        func now(_ url: URL) -> URL { names[GroupList.canonical(url)] ?? url }
        var groups = list.groups, shown: Int?, isParted = false
        var marks: [(URL, FileRecord?, FileBadgeExtras?)] = []
        for index in places {
            let old = groups[index], url = now(old.primary)
            func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
            let name = stem(url), new = ImageGroup(primary: url, companions: old.companions.compactMap {
                let at = now($0.url)
                // "a.xmp" and "a.dng.xmp" are both of "a.jpg".
                if stem(at) == name || $0.kind == .sidecar && stem(at.deletingPathExtension()) == name { return .init(url: at, kind: $0.kind) }
                isParted = true
                return nil
            }, primaryIsRAW: old.primaryIsRAW)
            groups[index] = new
            marks.append((new.primary, cullingRecords.removeValue(forKey: old.primary), fileBadges.removeValue(forKey: old.primary)))
            if displayedItem?.group.primary == old.primary { shown = index }
            for url in old.allURLs + new.allURLs {
                evictFromDecodeCache(url)
                headerPixelSizes[url] = nil
            }
        }
        // A reading of the folder was faster than this report and has listed the
        // photo with its new name already: once is enough.
        // (Or as the RAW of another one: a file is in one group only.)
        var doubled: Set<Int> = []
        for (url, _, _) in marks {
            guard let index = list.index(of: url), !places.contains(index) else { continue }
            let place = list.place(of: url) ?? -1       // -1: no group goes, and the list is another one all the same
            if place < 0 { groups[index] = groups[index].keeping { $0 != url } }
            doubled.insert(place)
        }
        if !doubled.isEmpty {
            for index in groups.indices.reversed() where doubled.contains(index) {
                groups.remove(at: index)
                if let at = shown, index < at { shown = at - 1 }
            }
        }
        for (url, record, extras) in marks {
            cullingRecords[url] = record
            fileBadges[url] = extras
        }
        if places.count == 1, doubled.isEmpty { list.replace(at: first, with: groups[first]) } else { list.replace(with: groups) }
        // The picture on the screen gets its new name in the same step, and a
        // turn that waits goes to the same photo.
        if let shown, let item = displayedItem {
            let url = now(item.shownURL)
            // One sees the RAW, and it is not of this photo now: until the photo is drawn, keys are not for the photo.
            let isOfThePhoto = groups[shown].allURLs.contains(url)
            displayedItem = DisplayedItem(group: isOfThePhoto ? groups[shown] : ImageGroup(primary: url, primaryIsRAW: true),
                                          listIndex: shown, generation: list.generation, shownURL: url)
            if contentRoot.isEditModeActive { contentRoot.editModeController.sourceURL = groups[shown].primary }
            // The info panel and a drag out of the photo, too: another photo can have the old name.
            contentRoot.setCurrentURL(url)
            refreshInspectorFileState()
            contentRoot.setLivePhotoMovie(groups[shown].livePhotoMovie, newPhoto: false)
            // Right after a swipe and behind the card of a broken photo the view still knows another one.
            let view = contentRoot.imageView
            // A turn for viewing only stays on the screen.
            if viewOnlyTurnedURLs.remove(item.shownURL) != nil { viewOnlyTurnedURLs.insert(url) }
            if view.sourceID == item.shownURL.absoluteString { view.sourceID = url.absoluteString }
        }
        if let waiting = pendingOrientation { pendingOrientation = PendingOrientation(url: now(waiting.url), seen: waiting.seen, ops: waiting.ops) }
        // The next rename can bring a photo to the name of a file that was left (Undo).
        if isParted { hasLooseFile = true }
        if hasLooseFile { insertAddedFiles(in: marks[0].0.deletingLastPathComponent()) }
        return true
    }

    /// Removed primaries leave the list; a removed companion only leaves
    /// its group. Returns the displayed group when it was removed.
    func applyRemovals(_ removed: [URL], changed: inout Bool) -> (Int, ImageGroup)? {
        guard !removed.isEmpty else { return nil }
        // Look the removed files up (a few) instead of resolving every
        // group's paths.
        let gone = Set(removed.map(GroupList.canonical))
        let touched = Set(removed.compactMap { list.index(of: $0) })
        var primaries: Set<URL> = []
        // An edit keeps its photo: see `letGoIfGone`.
        let edited = contentRoot.isEditModeActive ? displayedItem?.group.primary : nil
        for index in touched {
            guard let group = list[index] else { continue }
            if gone.contains(GroupList.canonical(group.primary)) {
                if group.primary != edited {
                    primaries.insert(group.primary)
                    alone.insert(group.primary.path)
                }
            } else if group.companions.contains(where: { gone.contains(GroupList.canonical($0.url)) }) {
                list.replace(at: index, with: group.keeping { !gone.contains(GroupList.canonical($0)) })
                changed = true
            }
        }
        guard !primaries.isEmpty else { return nil }
        let displayedPrimary = displayedItem?.group.primary
        let displayedIndex = displayedPrimary.flatMap { list.index(of: $0) }
        let removedGroups = list.remove(primaries: primaries)
        for entry in removedGroups { evictFromDecodeCache(entry.group.primary) }
        changed = true
        if let displayedPrimary, let displayedIndex,
           let hit = removedGroups.first(where: { $0.group.primary == displayedPrimary }) {
            // Removed items before the displayed one shift it left.
            let shift = removedGroups.filter { $0.index < displayedIndex }.count
            return (displayedIndex - shift, hit.group)
        }
        return nil
    }

    /// Lists the folder again and inserts groups the list doesn't have,
    /// each after its nearest listed predecessor in name order. A group
    /// that gained a companion (a RAW next to its JPEG) is swapped in place.
    /// A file is in one group only, and stays in it: a JPEG that comes to a RAW that is a
    /// photo of its own is a photo beside it, or Delete would take a file nobody sees.
    /// `again`: a name was gone already, so the folder is read once more; not for
    /// ever, a share can go on listing it.
    func insertAddedFiles(in folder: URL, again: Bool = true) {
        let hidden = Prefs.showHiddenFiles, before = leavings, began = ReadMoment.now
        #if DEBUG
        beforeScanForTesting?()
        scansForTesting += 1
        #endif
        Task { @MainActor [weak self] in
            #if DEBUG
            defer { self?.scansForTesting -= 1 }
            #endif
            guard let scanned = try? await FolderScanner.imageGroups(in: folder, showHidden: hidden),
                  let self else { return }
            #if DEBUG
            self.afterScanForTesting?()
            #endif
            // A file can have left since the folder was read, and its report
            // may have been here already.
            let files = scanned.flatMap(\.allURLs), unlisted = files.filter { self.list.index(of: $0) == nil }
            let there = await RealFile.stamps(unlisted)
            #if DEBUG
            self.beforeInsertForTesting?()
            #endif
            // A name left meanwhile, and its report was here: what was read is
            // old. Each new try needs another report, so this ends.
            guard before == self.leavings else { return self.insertAddedFiles(in: folder, again: again) }
            let groups = scanned.flatMap { group in
                let photo = self.list.index(of: group.primary)
                return group.companions.contains {
                    guard $0.kind == .raw else { return false }
                    let at = self.list.index(of: $0.url)
                    return at.map { $0 != photo } ?? (self.alone.contains($0.url.path) || OrientationWrites.isLeaving($0.url, since: began))
                } ? ImageGrouping.group(group.allURLs, options: .showBothFiles) : [group]
            }
            // One pass over the unchanged list (hash lookups), then one
            // insert: a per-file insert would rebuild the lookup each time.
            var changed = false, isOld = false
            var insertAt = 0
            // By name: all are in one folder, and the list can spell that another way (a link).
            lazy var present = Set(files.map(\.lastPathComponent))
            var additions: [RemovedGroup] = []
            for group in groups {
                // Shrike's own work tells nobody: what waits for the Trash or a Move is still in the folder.
                let index = self.list.index(of: group.primary)
                let isGone = index == nil && OrientationWrites.isLeaving(group.primary, since: began)
                    || group.allURLs.contains { there[$0] == nil && self.list.index(of: $0) == nil }
                if isGone { isOld = true }
                let new = group.keeping { self.list.index(of: $0).map { $0 == index } ?? true }
                if let index {
                    let current = self.list.groups[index]
                    // What it holds and is still there stays its own, also when that is this photo.
                    if !isGone, current != new, !current.companions.contains(where: { one in
                        let name = one.url.lastPathComponent
                        return !new.companions.contains { $0.url.lastPathComponent == name } && present.contains(name)
                    }), GroupList.canonical(current.primary) == GroupList.canonical(group.primary) {
                        self.list.replace(at: index, with: new)
                        changed = true
                    }
                    insertAt = index + additions.count + 1
                } else if !isGone {
                    additions.append(RemovedGroup(index: insertAt, group: new))
                    insertAt += 1
                }
            }
            if !additions.isEmpty {
                self.list.insert(additions)
                changed = true
            }
            for group in scanned { for url in group.allURLs { self.missed.remove(GroupList.canonical(url)) } }
            if changed {
                if self.isShowingEmptyState, !self.list.isEmpty {
                    self.hideEmptyState()
                    self.reloadList(showing: 0)
                } else {
                    self.syncListKeepingDisplayed()
                }
            }
            guard isOld else { return }
            if again { self.insertAddedFiles(in: folder, again: false) }
            // What waits for the Trash or a Move can stay, when that fails: then it is listed.
            guard let watched = self.watchedFolderPath, self.looksAgainIn != watched, !OrientationWrites.line.isEmpty else { return }
            self.looksAgainIn = watched
            OrientationWrites.whenWorkEnds.append { [weak self] in
                // Another folder since: its own look has asked for itself.
                guard let self, self.looksAgainIn == watched else { return }
                self.looksAgainIn = nil
                if self.watchedFolderPath == watched { self.insertAddedFiles(in: folder) }
            }
        }
    }

    /// Pushes the list to the decode queue, filmstrip and pill without
    /// navigating: the displayed item stays on screen as it is. It is found
    /// again by its own name or keeps the old one: another name on this picture
    /// would send Rotate, stars and Trash to a photo that nobody sees.
    /// `names`: photos that just got a new name.
    func syncListKeepingDisplayed(_ names: [String: URL] = [:]) {
        guard !list.isEmpty else { return }
        let shown = displayedItem.flatMap { item in
            list.place(of: item.group.primary).flatMap { index in
                list[index].map {
                    DisplayedItem(group: $0, listIndex: index, generation: list.generation,
                                  shownURL: item.shownURL)
                }
            }
        }
        let index = shown?.listIndex ?? min(max(0, intent.currentIndex), list.count - 1)
        // A navigation still in flight (→ onto a slow photo) is cancelled by the
        // coalesced list sync below, and nothing would ask for that photo again: the
        // viewer stayed on the low-res preview, or the dimmed old photo. The intent
        // cursor holds the photo the user asked for; find it in the NEW list.
        // Gone meanwhile: the shown photo again, for the same clean end.
        let wanted = (intent.sourceAt(intent.currentIndex) as? FileImageSource).map { names[GroupList.canonical($0.url)] ?? $0.url }
        let cursor = wanted.flatMap { list.index(of: $0) }
        // Nor for one that got its new name while it was read: that reading failed, and the card is up.
        var pendingTarget = navCoalescer.isIdle && (names.isEmpty || !contentRoot.isShowingDecodeError) ? nil : cursor
        if pendingTarget == nil, !contentRoot.isEditModeActive, !navCoalescer.isIdle || (displayedItem != nil && shown == nil) {
            // Without its photo in the list the window goes to the place it is at.
            pendingTarget = index
        }
        if let shown { displayedItem = shown }
        // The RAW on the screen is gone, its JPEG is not.
        let isRAWGone = shown.map { !$0.group.allURLs.contains($0.shownURL) } ?? false
        // A pair that shows its RAW, or is about to, still does.
        let sources = sources(replacing: cursor ?? index, with: cursor == nil ? (isRAWGone ? nil : shown?.shownURL) : wanted)
        let beside = photosBeside
        // The cursor stays where the user wants to go: another report can come before.
        intent.setNavigation(list: sources, currentIndex: pendingTarget ?? index)
        // Another photo is next now: not the one that slides in.
        if beside != photosBeside { contentRoot.imageView.cancelActiveSwipe() }
        updateTitle()
        loadCullingRecords()
        if isRAWGone, pendingTarget == nil, let group = list[index] { return swapShownSource(at: index, to: group.primary, group: group) }
        let total = list.count
        let name = list[index]?.displayName
        contentRoot.showNavigationPosition(index: index, total: total, filename: name)
        let navigation = self.navigation
        coalesceNav { [weak self] in
            await navigation.setNavigation(list: sources, currentIndex: index)
            if let pendingTarget, !Task.isCancelled {
                // Finish the navigation the sync cancelled; it paints the photo and
                // clears the dim, the hairline and the PREVIEW badge itself.
                await self?.navigate(to: pendingTarget)
                return
            }
            await self?.updateFilmstrip(centeredOn: index)
        }
    }

    /// Decodes the displayed file again (caches evicted by the caller)
    /// and swaps the pixels in, keeping zoom, pan and view rotation
    /// (the file was modified).
    func redrawDisplayedKeepingView(fit: Bool = false) {
        Task { @MainActor [weak self] in await self?.redrawDisplayedKeepingViewNow(fit: fit) }
    }

    /// The same, for a caller that must wait until the new pixels are in.
    func redrawDisplayedKeepingViewNow(fit: Bool = false) async {
        #if DEBUG
        reportsInWorkForTesting += 1
        defer { reportsInWorkForTesting -= 1 }
        #endif
        // A late watcher event can arrive after the window closed: draw nothing. Nor over
        // an edit, which shows what Save will write; its end draws the file again.
        guard !didTearDown, !contentRoot.isEditModeActive, let item = displayedItem else { return }
        let url = item.group.primary
        let navigation = self.navigation
        // Snapshot dimensions before the async decode can overlap another
        // watcher redraw. The first redraw may swap in new pixels and clear
        // the view's size before a second redraw reaches its own apply step.
        let knownDrawnSize = headerPixelSizes[item.shownURL]
            ?? headerPixelSizes[url]
            ?? contentRoot.imageView.sourcePixelSize
        do {
            await navigation.decodeQueue.evict(url: url)
            if item.isRAWShown { await navigation.decodeQueue.evict(url: item.shownURL) }
            guard !self.didTearDown, let index = self.list.index(of: url), let source = self.intent.sourceAt(index)?.id,
                  let entry = try? await navigation.jumpEntry(to: index),
                  !self.didTearDown, self.displayedItem?.group.primary == url else { return }
            // The decode queue still had the list from before.
            guard entry.sourceID == source else { return self.reloadList(showing: self.intent.currentIndex) }
            #if DEBUG
            await self.redrawAfterDecodeForTesting?()
            #endif
            guard !self.didTearDown, !self.contentRoot.isEditModeActive, self.displayedItem?.group.primary == url else { return }
            let view = self.contentRoot.imageView
            // Keep the last known dimensions attached to the displayed
            // pixels while the file's replacement is decoded and its new
            // metadata is read. setImage clears this value when the source
            // ID changes; that transient nil can outlive a delayed watcher
            // event on a loaded host.
            let mode = view.contentMode
            let zoom = view.zoom
            let pan = view.pan
            self.contentRoot.setImage(entry.image, index: index, total: self.list.count,
                                      sourceID: entry.sourceID,
                                      prepared: entry.prepared as? DisplayTexture, resourceLease: entry.resourceLease, imageIsLazy: entry.imageIsLazy, readAt: entry.readAt)
            self.contentRoot.histogramImageShown(entry.image, url: url)
            // The fresh decode carries the file's orientation.
            view.resetOrientation()
            // The file changed: its size is read again.
            self.headerPixelSizes[url] = nil
            self.headerPixelSizes[item.shownURL] = nil
            view.sourcePixelSize = knownDrawnSize
            if fit {
                view.zoomToFit()
            } else {
                view.contentMode = mode
                if case .bestFit = mode {} else { view.zoom = zoom }
                view.pan = pan
            }
            self.updateTitle()
            self.redrawCount &+= 1
        }
    }

    // MARK: - Folder gone

    /// The watched folder was deleted, moved or unmounted.
    func showFolderGone(_ folder: URL) {
        stopWatching()
        list.replace(with: [])
        displayedItem = nil
        reloadList(showing: 0)
        showEmptyState(ViewerEmptyStateView.folderGone(folder), folder: folder)
    }
}
