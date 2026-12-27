#if os(iOS)
import CarPlay
import Observation
import ToccataCore

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    /// The interface controller owns the templates. Navigation within a large
    /// list updates its sections, without pushing a template per page.
    private final class ListState {
        weak var template: CPListTemplate?
        var page: CarPlayListPage
        var revision: UUID
        var renderID = UUID()
        var missingImages: [[CarPlayArtwork.Cover]: [CPListItem]] = [:]
        var imageTask: Task<Void, Never>?

        init(template: CPListTemplate, page: CarPlayListPage, revision: UUID) {
            self.template = template
            self.page = page
            self.revision = revision
        }

        deinit { imageTask?.cancel() }
    }

    /// Position changes alone must not rebuild large lists on every audio tick.
    private struct DisplayState: Equatable {
        let generation: UUID
        let revision: UUID
        let offline: Bool
        let downloads: Set<Song.ID>
        let favorites: Set<Song.ID>
        let recent: [Album.ID]
        let sources: [RecentPlaybackSource]
        let index: Int
        let isPlaying: Bool
        let controls: CarPlayNowPlaying?
    }

    private let music = MusicModel.shared
    private lazy var artwork = CarPlayArtwork(music: music)
    private weak var interfaceController: CPInterfaceController?
    private weak var rootTemplate: CPTabBarTemplate?
    private var configuration: CPSessionConfiguration?
    private var installedTabs: [CarPlayTab] = []
    private var carPlay: CarPlayController?
    private var lists: [ListState] = []
    private var sessionID: UUID?
    private var displayed: DisplayState?
    private var accountTask: Task<Void, Never>?

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect controller: CPInterfaceController) {
        disconnect()
        let session = UUID()
        sessionID = session
        interfaceController = controller
        controller.delegate = self
        carPlay = CarPlayController(backend: music, limitsProvider: Self.liveLimits)
        configuration = CPSessionConfiguration(delegate: self)
        observeModelChanges(for: session)
        // The car may be the first scene launched, without a phone window.
        accountTask = Task { [music] in await music.prepareForExternalAccess(inBackground: true) }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController controller: CPInterfaceController) {
        guard controller === interfaceController else { return }
        disconnect()
    }

    private func disconnect() {
        guard sessionID != nil else { return }
        sessionID = nil
        accountTask?.cancel()
        accountTask = nil
        interfaceController?.delegate = nil
        interfaceController = nil
        configuration?.delegate = nil
        configuration = nil
        rootTemplate?.delegate = nil
        rootTemplate = nil
        installedTabs = []
        carPlay = nil
        lists.removeAll()
        displayed = nil
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([])
    }

    private static func liveLimits() -> CarPlayLimits {
        CarPlayLimits(
            maximumTabCount: CPTabBarTemplate.maximumTabCount,
            maximumItemCount: CPListTemplate.maximumItemCount,
            maximumSectionCount: CPListTemplate.maximumSectionCount
        )
    }

    private func installTabs(_ carPlay: CarPlayController) {
        guard let session = sessionID, let controller = interfaceController else { return }
        let tabs = carPlay.rootTabs()
        guard !tabs.isEmpty else { return }
        rootTemplate?.delegate = nil
        lists.removeAll()
        let root = CPTabBarTemplate(templates: tabs.map { makeTabTemplate($0, using: carPlay) })
        installedTabs = tabs
        rootTemplate = root
        root.delegate = self
        controller.setRootTemplate(root, animated: false) { [weak self, weak root] success, _ in
            guard let self, self.sessionID == session, let root, root === self.rootTemplate else { return }
            if success { self.refreshLists() }
        }
    }

    private func makeTabTemplate(_ tab: CarPlayTab, using carPlay: CarPlayController) -> CPListTemplate {
        let template = makeListTemplate(from: carPlay.page(for: .tab(tab)))
        template.tabTitle = tab.title
        template.tabImage = UIImage(systemName: tab.symbolName)
        return template
    }

    private func refreshLists() {
        guard let carPlay, let controller = interfaceController, let root = rootTemplate else { return }
        let tabs = carPlay.rootTabs()
        if !tabs.isEmpty, tabs != installedTabs {
            let existing = Dictionary(uniqueKeysWithValues: zip(installedTabs, root.templates))
            let templates = tabs.map { existing[$0] ?? makeTabTemplate($0, using: carPlay) }
            installedTabs = tabs
            root.updateTemplates(templates)
            for template in existing.values where !templates.contains(where: { $0 === template }) {
                lists.removeAll { $0.template === template }
            }
        }
        let top = controller.topTemplate
        let visible = (top as? CPTabBarTemplate)?.selectedTemplate ?? top
        lists.removeAll { $0.template == nil }
        for list in lists {
            guard let template = list.template else { continue }
            let page = carPlay.page(for: list.page.route)
            if page != list.page || list.revision != music.libraryRevision { render(page, in: list) }
            if visible === template {
                loadImages(in: list)
            } else {
                list.imageTask?.cancel()
                list.imageTask = nil
            }
        }
    }

    private func handle(_ action: CarPlayAction, in list: ListState) {
        guard let carPlay, list.template != nil else { return }
        switch carPlay.perform(action) {
        case .opened(let page):
            if page.route.list == list.page.route.list {
                render(page, in: list)
                loadImages(in: list)
            } else if let controller = interfaceController, let session = sessionID {
                let template = makeListTemplate(from: page)
                controller.pushTemplate(template, animated: true) { [weak self, weak template] success, _ in
                    guard let self, self.sessionID == session, let template else { return }
                    if success { self.refresh(template) }
                    else { self.lists.removeAll { $0.template === template } }
                }
            }
        case .playbackStarted:
            guard let controller = interfaceController else { return }
            let nowPlaying = CPNowPlayingTemplate.shared
            if controller.topTemplate !== nowPlaying, controller.templates.count < 5 {
                controller.pushTemplate(nowPlaying, animated: true) { _, _ in }
            }
        case .ignoredStale:
            if let template = list.template { refresh(template) }
        }
    }

    private func makeListTemplate(from page: CarPlayListPage) -> CPListTemplate {
        let template = CPListTemplate(title: page.title, sections: [])
        let list = ListState(template: template, page: page, revision: music.libraryRevision)
        lists.append(list)
        render(page, in: list)
        return template
    }

    private func render(_ page: CarPlayListPage, in list: ListState) {
        guard let template = list.template, let carPlay else { return }
        list.imageTask?.cancel()
        list.imageTask = nil
        list.missingImages.removeAll()
        list.page = page
        list.revision = music.libraryRevision
        list.renderID = UUID()
        let generation = music.accountGeneration
        let activate: @MainActor (CarPlayAction) -> Void = { [weak self, weak list, session = sessionID, renderID = list.renderID] action in
            guard let self, let list, self.sessionID == session, self.music.accountGeneration == generation,
                  list.renderID == renderID else { return }
            self.handle(action, in: list)
        }
        let sections = page.sections.map { section in
            let items = section.rows.map { row in
                let covers = artwork.covers(for: row, controller: carPlay)
                let image: UIImage?
                let needsCover: Bool
                if let first = covers.first, let cached = artwork.cached(first) {
                    image = cached.preparingThumbnail(of: CPListItem.maximumImageSize)
                    needsCover = false
                } else {
                    switch row.icon {
                    case .symbol(let name): image = UIImage(systemName: name)
                    case .albumArtwork: image = UIImage(systemName: "music.note")
                    }
                    needsCover = !covers.isEmpty
                }
                let item = CPListItem(text: row.title, detailText: row.detail, image: image)
                if needsCover { list.missingImages[covers, default: []].append(item) }
                if row.showsDisclosure { item.accessoryType = .disclosureIndicator }
                item.isPlaying = row.isPlaying
                item.handler = { _, completion in
                    defer { completion() }
                    activate(row.action)
                }
                return item
            }
            return CPListSection(items: items, header: section.header, sectionIndexTitle: nil)
        }
        template.emptyViewTitleVariants = [page.emptyTitle]
        template.trailingNavigationBarButtons = page.barActions.map { row in
            CPBarButton(title: row.title) { _ in activate(row.action) }
        }
        template.updateSections(sections)
    }

    /// Only resolve missing covers on a visible list. Group repeated album
    /// covers and keep just one asynchronous request in flight per list.
    private func loadImages(in list: ListState) {
        guard list.imageTask == nil, !list.missingImages.isEmpty else { return }
        list.imageTask = Task { [weak list, artwork, missing = list.missingImages] in
            for (covers, items) in missing {
                guard !Task.isCancelled, list?.template != nil else { return }
                guard let image = await artwork.load(covers), !Task.isCancelled, list?.template != nil else { continue }
                let thumbnail = image.preparingThumbnail(of: CPListItem.maximumImageSize)
                for item in items { item.setImage(thumbnail) }
                list?.missingImages.removeValue(forKey: covers)
            }
            if !Task.isCancelled { list?.imageTask = nil }
        }
    }

    private func refresh(_ template: CPListTemplate) {
        guard let list = lists.first(where: { $0.template === template }), let carPlay else { return }
        let page = carPlay.page(for: list.page.route)
        if page != list.page || list.revision != music.libraryRevision { render(page, in: list) }
        loadImages(in: list)
    }

    private func updateControls(_ state: CarPlayNowPlaying?, session: UUID) {
        guard let state else {
            CPNowPlayingTemplate.shared.updateNowPlayingButtons([])
            return
        }
        let handle: @MainActor (CarPlayNowPlaying.Control) -> Void = { [weak self, generation = music.accountGeneration] control in
            guard let self, self.sessionID == session, self.music.accountGeneration == generation else { return }
            self.carPlay?.perform(control, for: state.entryID)
        }
        let heart = UIImage(systemName: state.isFavorite ? "heart.fill" : "heart") ?? UIImage()
        let favorite = CPNowPlayingImageButton(image: heart) { _ in handle(.favorite) }
        favorite.isSelected = state.isFavorite
        favorite.isEnabled = state.canFavorite
        // CarPlay reads the native buttons' selection from MPRemoteCommandCenter,
        // which NowPlayingController keeps synchronized with the phone queue.
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([
            favorite,
            CPNowPlayingRepeatButton { _ in handle(.repeatMode) },
            CPNowPlayingShuffleButton { _ in handle(.shuffle) }
        ])
    }

    private func observeModelChanges(for session: UUID) {
        guard sessionID == session, let carPlay else { return }
        let next = withObservationTracking {
            DisplayState(generation: music.accountGeneration, revision: music.libraryRevision, offline: music.isOffline,
                         downloads: music.downloadedSongIDs, favorites: music.favorites, recent: music.recentlyPlayed.map(\.id),
                         sources: music.recentSources, index: music.queue.index, isPlaying: music.queue.isPlaying, controls: carPlay.nowPlaying)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeModelChanges(for: session) }
        }
        guard next != displayed else { return }
        let previous = displayed
        displayed = next
        if next.controls != previous?.controls || next.generation != previous?.generation {
            updateControls(next.controls, session: session)
        }
        if next.generation != previous?.generation {
            installTabs(carPlay)
        } else {
            refreshLists()
        }
    }
}

extension CarPlaySceneDelegate: CPTabBarTemplateDelegate {
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        guard tabBarTemplate === rootTemplate else { return }
        refreshLists()
    }
}

extension CarPlaySceneDelegate: CPInterfaceControllerDelegate {
    func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
        if let list = aTemplate as? CPListTemplate { refresh(list) }
    }

    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        refreshLists()
    }
}

extension CarPlaySceneDelegate: CPSessionConfigurationDelegate {
    func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                              limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface) {
        guard sessionConfiguration === configuration else { return }
        refreshLists()
    }
}
#endif
