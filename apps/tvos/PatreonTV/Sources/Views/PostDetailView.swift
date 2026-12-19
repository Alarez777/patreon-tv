//
//  PostDetailView.swift
//  PatreonTV
//
//  Full detail for a single post. Fetches by ID (which returns the media
//  relationship with the Mux HLS URL if the current session can view it).
//

import NukeUI
import SwiftUI
import os.log

struct PostDetailView: View {

    let postID: String
    /// When true (Top Shelf "Play", deep links with /play), playback starts as
    /// soon as the post loads.
    var autoplay: Bool = false
    /// Set when this post was opened from within a collection. Makes the Up Next
    /// overlay advance through the collection (oldest→newest) instead of the
    /// creator's feed.
    var collectionID: String? = nil
    /// Ordered playable post IDs from the shelf the post was opened from
    /// (left→right). When set, Up Next advances to the next card on the right
    /// (skipping finished posts) instead of the creator's feed.
    var queue: [String]? = nil
    /// Where this post was opened from; selects the auto-advance preference.
    var autoplaySource: AutoplaySource
    /// Opens an episode with autoplay (remote Play button). The second argument
    /// is the collection the episode belongs to, when known. Supplied by the
    /// hosting stack.
    var onPlayPost: ((String, String?) -> Void)? = nil

    init(
        postID: String,
        autoplay: Bool = false,
        collectionID: String? = nil,
        queue: [String]? = nil,
        autoplaySource: AutoplaySource,
        onPlayPost: ((String, String?) -> Void)? = nil
    ) {
        self.postID = postID
        self.autoplay = autoplay
        self.collectionID = collectionID
        self.queue = queue
        self.autoplaySource = autoplaySource
        self.onPlayPost = onPlayPost
        _currentPostID = State(initialValue: postID)
    }

    /// The post currently shown/playing. Starts as `postID` and advances when
    /// the user accepts an Up Next suggestion.
    @State private var currentPostID: String
    /// The next post queued by the Up Next overlay after playback finishes.
    @State private var upNext: Post?
    /// The next post resolved ahead of time so the Up Next card can appear
    /// instantly in the final seconds.
    @State private var queuedNext: Post?
    /// Seconds left shown on the Up Next card, driven by the player.
    @State private var upNextCountdown: Int?
    /// Set when the viewer cancels the Up Next suggestion: the current video
    /// finishes but the next one doesn't start.
    @State private var upNextCancelled = false
    @State private var post: Post?
    @State private var campaign: Campaign?
    /// Collections this post belongs to (for the "In this collection" shelf).
    @State private var collections: [PatreonCollection] = []
    /// Poll attached to this post, rendered read-only.
    @State private var poll: Poll?
    @State private var pollChoices: [PollChoice] = []
    @State private var pollSelectedChoiceIDs: Set<String> = []
    /// Images attached to an `image_file` post, in response order.
    @State private var imageURLs: [URL] = []
    @State private var showImageViewer = false
    @State private var showCollectionPicker = false
    @State private var videoDuration: Double?
    @State private var heroImageURL: URL?
    @State private var mediaURL: URL?
    @State private var errorMessage: String?
    @State private var playbackErrorMessage: String?
    /// Set while the player cover is still on screen; promoted to
    /// `playbackErrorMessage` in the cover's `onDismiss` so the alert never
    /// tries to present on top of the (still-dismissing) full-screen cover.
    @State private var pendingPlaybackError: String?
    /// Drives initial focus onto the Play button rather than the first
    /// focusable (the creator-name link), which felt arbitrary.
    @FocusState private var focusedControl: FocusTarget?

    private enum FocusTarget: Hashable { case play, viewImages }
    @State private var isLoading = true
    @State private var playbackSource: MediaPlaybackSource?
    @State private var isPreparingPlayback = false
    @State private var didAutoplay = false
    /// Bumped to force a re-read of PlaybackProgressStore after we clear it.
    @State private var resumeProgressStamp = UUID()

    private let log = Logger(subsystem: "com.patreontv.PatreonTV", category: "PostDetail")

    var body: some View {
        Group {
            if isLoading {
                ProgressView().controlSize(.large)
            } else if let post {
                loaded(post: post)
            } else if let errorMessage {
                ErrorView(message: errorMessage) { Task { await load() } }
            }
        }
        .task { await load() }
        .background(PatreonColors.background.ignoresSafeArea())
        .fullScreenCover(item: $playbackSource, onDismiss: {
            // The cover is fully gone now — safe to raise a deferred error alert.
            if let pending = pendingPlaybackError {
                pendingPlaybackError = nil
                playbackErrorMessage = pending
            }
        }) { source in
            ZStack {
                player(for: source)
                    // Changing the source must rebuild the player — the host VC
                    // configures its AVPlayer exactly once.
                    .id(source.id)
                    .ignoresSafeArea()

                // No Up Next surface at all when auto-advance is off for this
                // source: no card, no thumbnail, no countdown.
                if let next = upNext, autoplayEnabled {
                    UpNextOverlayView(
                        post: next,
                        creatorName: campaign?.attributes.name,
                        countdown: upNextCountdown
                    )
                    .ignoresSafeArea()
                }
            }
        }
        .alert(
            "Playback Problem",
            isPresented: Binding(
                get: { playbackErrorMessage != nil },
                set: { if !$0 { playbackErrorMessage = nil } }
            )
        ) {
            Button("Try Again") { Task { await prepareAndPlay() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(playbackErrorMessage ?? "")
        }
        .sheet(isPresented: $showCollectionPicker) {
            CollectionPickerSheet(collections: collections, focusPostID: currentPostID)
        }
    }

    /// Audio posts get the custom now-playing screen; video uses the native
    /// AVPlayerViewController wrapper.
    @ViewBuilder
    private func player(for source: MediaPlaybackSource) -> some View {
        switch source.kind {
        case .audio:
            AudioPlayerView(
                source: source,
                post: post,
                campaign: campaign,
                resumeSeconds: resumeProgress?.positionSeconds,
                onPlaybackFailure: { message in
                    presentPlaybackError(message)
                },
                onPlaybackEnded: {
                    Task { await handlePlaybackEnded() }
                }
            )
        case .video:
            PlayerView(
                source: source,
                title: post?.attributes.title ?? "",
                postID: currentPostID,
                resumeSeconds: resumeProgress?.positionSeconds,
                post: post,
                campaign: campaign,
                duration: videoDuration,
                onPlaybackFailure: { message in
                    presentPlaybackError(message)
                },
                onPlaybackEnded: { postID in
                    guard postID == currentPostID else { return }
                    Task { await handlePlaybackEnded() }
                },
                onUpNextTick: { postID, remaining in
                    guard postID == currentPostID else { return }
                    handleUpNextTick(remaining)
                },
                upNextActive: upNext != nil && autoplayEnabled,
                onPlayNext: {
                    guard let next = upNext else { return }
                    Task { await playNext(next) }
                },
                onCancelUpNext: { cancelUpNext() },
                episodes: collectionEpisodes,
                onSelectEpisode: { id in selectEpisode(id) }
            )
        }
    }

    /// Episodes of the collection this post belongs to (cached when the
    /// collection was opened), for the player's Episodes info tab.
    private var collectionEpisodes: [Post] {
        guard let collection = collections.first else { return [] }
        return CollectionPostsCache.shared.posts(for: collection.id) ?? []
    }

    /// Switch playback to another episode of the collection without leaving the
    /// player.
    private func selectEpisode(_ id: String) {
        guard id != currentPostID else { return }
        currentPostID = id
        Task { await prepareAndPlay() }
    }

    @ViewBuilder
    private func loaded(post: Post) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 40) {
                hero(post: post)
                    .padding(.bottom, -40)

                metadataSection(post: post)

                playbackSection(post: post)

                imageSection(post: post)

                if let collection = collections.first {
                    CollectionEpisodesShelf(
                        title: collection.attributes.title ?? L10n.string("Collection"),
                        collectionID: collection.id,
                        currentPostID: post.id,
                        onPlay: { id in onPlayPost?(id, collection.id) }
                    )
                }

                descriptionSection(post: post)

                pollSection(post: post)

                Spacer(minLength: 60)
            }
        }
        .scrollClipDisabled()
        .defaultFocus($focusedControl, defaultFocusTarget(post: post))
    }

    /// Where focus lands when the page opens: the image "View" button for image
    /// posts, otherwise the Play button.
    private func defaultFocusTarget(post: Post) -> FocusTarget? {
        if post.attributes.postType == .imageFile, !imageURLs.isEmpty {
            return .viewImages
        }
        return .play
    }

    @ViewBuilder
    private func hero(post: Post) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let heroImageURL {
                    LazyImage(url: heroImageURL) { state in
                        if let image = state.image {
                            image.resizable().aspectRatio(contentMode: .fill)
                        } else {
                            heroPlaceholder(post: post)
                        }
                    }
                } else {
                    heroPlaceholder(post: post)
                }
            }
            .frame(height: 640)
            .frame(maxWidth: .infinity)
            .clipped()

            LinearGradient(
                colors: [Color.black.opacity(0.9), Color.black.opacity(0.35), Color.clear],
                startPoint: .bottom,
                endPoint: .top
            )
            .frame(height: 640)
            .frame(maxWidth: .infinity)

            // Horizontal scrim: darkens the left ~two-thirds where the title/creator
            // sit so busy thumbnails (e.g. baked-in chapter lists) recede on the right.
            LinearGradient(
                colors: [Color.black.opacity(0.92), Color.black.opacity(0.6), Color.black.opacity(0.15)],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 640)
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 12) {
                if post.attributes.isPaid == true {
                    Text("PATRON")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(PatreonColors.brand.opacity(0.95))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }

                Text(post.attributes.title ?? L10n.string("Untitled"))
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)

                if let subtitle = heroSubtitle(post: post) {
                    Text(subtitle)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 60)
            .padding(.bottom, 60)
            .frame(maxWidth: 1200, alignment: .leading)
        }
    }

    private func heroPlaceholder(post: Post) -> some View {
        ZStack {
            LinearGradient(
                colors: [PatreonColors.background, PatreonColors.cardSurface],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: post.attributes.postType.iconName)
                .font(.system(size: 80))
                .foregroundStyle(PatreonColors.tertiaryText)
        }
    }

    @ViewBuilder
    private func metadataSection(post: Post) -> some View {
        HStack(spacing: 24) {
            if let campaign {
                NavigationLink(value: DeepLinkDestination.creator(id: campaign.id)) {
                    Label(campaign.attributes.name ?? L10n.string("Creator"), systemImage: "person.circle.fill")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.bordered)
            }

            if collections.count == 1, let collection = collections.first {
                NavigationLink(value: DeepLinkDestination.collection(id: collection.id, focusPostID: post.id)) {
                    Label("Collection", systemImage: "square.stack")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.bordered)
            } else if collections.count > 1 {
                Button {
                    showCollectionPicker = true
                } label: {
                    Label("Collections", systemImage: "square.stack")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.bordered)
            }

            if let published = formattedPublishedDate(post.attributes.publishedAt) {
                Label(published, systemImage: "calendar")
                    .font(.title3)
                    .foregroundStyle(PatreonColors.secondaryText)
            }

            if let duration = videoDuration, duration > 0 {
                Label(formatTime(duration), systemImage: "clock")
                    .font(.title3)
                    .foregroundStyle(PatreonColors.secondaryText)
            }

            if let likes = post.attributes.likeCount, likes > 0 {
                Label("\(likes)", systemImage: "heart")
                    .font(.title3)
                    .foregroundStyle(PatreonColors.secondaryText)
            }

            if let comments = post.attributes.commentCount, comments > 0 {
                NavigationLink(value: DeepLinkDestination.comments(postID: post.id, commentCount: comments)) {
                    Label(L10n.format("format.postComments", L10n.number(comments)), systemImage: "bubble.left")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(L10n.format("format.postCommentsAccessibility", L10n.number(comments)))
            }
        }
        .padding(.horizontal, 60)
        .focusSection()
    }

    @ViewBuilder
    private func playbackSection(post: Post) -> some View {
        if playbackSource != nil || mediaURL != nil {
            VStack(alignment: .leading, spacing: 20) {
                if let progress = resumeProgress, progress.durationSeconds > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: progress.positionSeconds / progress.durationSeconds)
                            .tint(PatreonColors.brand)
                        Text(L10n.format("format.watched", formatTime(progress.positionSeconds), formatTime(progress.durationSeconds)))
                            .font(.subheadline)
                            .foregroundStyle(PatreonColors.secondaryText)
                    }
                }

                HStack(spacing: 16) {
                    Button {
                        Task { await prepareAndPlay() }
                    } label: {
                        Label(playButtonLabel, systemImage: "play.fill")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 48)
                            .padding(.vertical, 20)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PatreonColors.brand)
                    .disabled(isPreparingPlayback)
                    .focused($focusedControl, equals: .play)
                    // The Siri Remote Play button starts playback too, not just
                    // the select/click.
                    .onPlayPauseCommand { Task { await prepareAndPlay() } }

                    if resumeProgress != nil {
                        Button {
                            startOver()
                        } label: {
                            Text("Start Over")
                                .font(.title3.weight(.medium))
                                .padding(.horizontal, 32)
                                .padding(.vertical, 20)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isPreparingPlayback)
                        .onPlayPauseCommand { startOver() }
                    }
                }

                if isPreparingPlayback {
                    ProgressView("Loading video…")
                }
            }
            .padding(.horizontal, 60)
            .focusSection()
        } else if post.attributes.currentUserCanView == false {
            lockedNotice
        }
    }

    @ViewBuilder
    private func descriptionSection(post: Post) -> some View {
        // ReadingTextView insets its rows by 16 for the focus highlight, so
        // 44 + 16 keeps the text at the page's 60pt margin.
        if let teaser = post.attributes.teaser, !teaser.isEmpty {
            ReadingTextView(
                text: AttributedString(teaser),
                font: .title3,
                color: PatreonColors.secondaryText,
                // Title3 wraps sooner than body text.
                charactersPerLine: 60
            )
            .padding(.horizontal, 44)
            .frame(maxWidth: 1400, alignment: .leading)
        }

        if let content = PostBody.attributed(post.attributes) {
            ReadingTextView(
                text: content,
                font: .body,
                color: PatreonColors.primaryText.opacity(0.9)
            )
            .padding(.horizontal, 44)
            .frame(maxWidth: 1400, alignment: .leading)
        }
        // No filler when both teaser and content are empty — many video posts
        // have no description text, and "Video from <creator>" added nothing.
    }

    @ViewBuilder
    private func imageSection(post: Post) -> some View {
        if post.attributes.postType == .imageFile, !imageURLs.isEmpty {
            Button {
                showImageViewer = true
            } label: {
                Label(
                    imageURLs.count > 1
                        ? L10n.format("format.viewImages", L10n.number(imageURLs.count))
                        : L10n.string("View"),
                    systemImage: "arrow.up.left.and.arrow.down.right"
                )
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 32)
                .padding(.vertical, 18)
            }
            .buttonStyle(.borderedProminent)
            .tint(PatreonColors.brand)
            .focused($focusedControl, equals: .viewImages)
            .onPlayPauseCommand { showImageViewer = true }
            .padding(.horizontal, 60)
            .focusSection()
            .fullScreenCover(isPresented: $showImageViewer) {
                ImageViewer(images: imageURLs)
            }
        }
    }

    @ViewBuilder
    private func pollSection(post: Post) -> some View {
        if post.attributes.postType == .poll, let poll, !pollChoices.isEmpty {
            PollSection(
                poll: poll,
                choices: pollChoices,
                selectedChoiceIDs: pollSelectedChoiceIDs
            )
            .padding(.horizontal, 60)
        }
    }

    private func heroSubtitle(post: Post) -> String? {
        var parts: [String] = []
        if let name = campaign?.attributes.name {
            parts.append(name)
        }
        if let type = postTypeLabel(post.attributes.postType) {
            parts.append(type)
        }
        if let duration = videoDuration, duration > 0 {
            parts.append(formatTime(duration))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func postTypeLabel(_ type: Post.PostType?) -> String? {
        switch type {
        case .videoExternalFile, .videoEmbed: L10n.string("Video")
        case .audioFile, .audioEmbed, .podcast: L10n.string("Audio")
        case .imageFile: L10n.string("Image")
        case .textOnly: L10n.string("Post")
        case .link: L10n.string("Link")
        case .poll: L10n.string("Poll")
        case .livestreamYoutube, .livestreamCrowdcast: L10n.string("Livestream")
        case .other, nil: nil
        }
    }

    private func formattedPublishedDate(_ iso: String?) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else {
            return nil
        }
        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted)
                .locale(AppLanguage.current.locale)
        )
    }

    private var resumeProgress: PlaybackProgress? {
        _ = resumeProgressStamp
        guard let p = PlaybackProgressStore.shared.progress(for: currentPostID),
              !p.isFinished,
              p.positionSeconds > 5
        else { return nil }
        return p
    }

    private var playButtonLabel: String {
        if let p = resumeProgress {
            return L10n.format("format.resumeFrom", formatTime(p.positionSeconds))
        }
        return L10n.string("Play")
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }

    private var lockedNotice: some View {
        HStack(spacing: 16) {
            Image(systemName: "lock.fill")
            Text("This post is only available to patrons at a higher tier.")
        }
        .font(.title3)
        .foregroundStyle(PatreonColors.secondaryText)
        .padding(.horizontal, 60)
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let doc = try await PatreonClient.shared.post(id: currentPostID)
            apply(document: doc)
        } catch {
            errorMessage = (error as? PatreonError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoading = false

        // Honor the autoplay flag from Top Shelf / deep links / remote Play,
        // exactly once per presentation. Image posts open their viewer instead
        // of trying (and failing) to start playback.
        if autoplay, !didAutoplay, post != nil {
            didAutoplay = true
            if post?.attributes.postType == .imageFile, !imageURLs.isEmpty {
                showImageViewer = true
            } else if mediaURL != nil {
                await prepareAndPlay()
            }
        }
    }

    private func apply(document doc: SingleResource<Post>) {
        post = doc.data
        mediaURL = MediaPlaybackResolver.resolve(from: doc)?.url

        var resolvedCampaign: Campaign?
        var resolvedDuration: Double?
        var resolvedHero: URL?

        for inc in doc.included ?? [] {
            switch inc {
            case .campaign(let c):
                resolvedCampaign = c
            case .media(let m):
                if resolvedDuration == nil {
                    resolvedDuration = m.attributes.display?.duration
                }
                if resolvedHero == nil {
                    resolvedHero = m.attributes.display?.defaultThumbnail?.url
                }
            default:
                break
            }
        }

        campaign = resolvedCampaign
        videoDuration = resolvedDuration
        heroImageURL = resolvedHero
            ?? doc.data.attributes.posterImageURL

        collections = (doc.included ?? []).compactMap {
            if case .collection(let collection) = $0 { return collection }
            return nil
        }

        poll = (doc.included ?? []).compactMap {
            if case .poll(let poll) = $0 { return poll }
            return nil
        }.first
        pollChoices = (doc.included ?? []).compactMap {
            if case .pollChoice(let choice) = $0 { return choice }
            return nil
        }.sorted { ($0.attributes.position ?? 0) < ($1.attributes.position ?? 0) }
        pollSelectedChoiceIDs = Set((doc.included ?? []).compactMap { inc -> String? in
            guard case .pollResponse(let response) = inc,
                  let choiceID = response.relationships?.choice?.data?.id
            else { return nil }
            return choiceID
        })

        var mediaByID: [String: Media] = [:]
        for inc in doc.included ?? [] {
            if case .media(let media) = inc { mediaByID[media.id] = media }
        }
        let orderedImages = (doc.data.relationships?.images?.data ?? []).compactMap { ref -> URL? in
            guard let urls = mediaByID[ref.id]?.attributes.imageURLs else { return nil }
            return urls.original ?? urls.defaultLarge ?? urls.url
        }
        if !orderedImages.isEmpty {
            imageURLs = orderedImages
        } else if let single = doc.data.attributes.image?.largeURL ?? doc.data.attributes.image?.url {
            imageURLs = [single]
        } else {
            imageURLs = []
        }
    }

    // MARK: - Up Next

    /// Called ~once a second during the final seconds: shows the Up Next card
    /// once we enter the window and keeps its countdown in sync with the video.
    /// With auto-advance off this is a no-op — no card, no buttons, no
    /// countdown — because there is nothing to suggest or advance to.
    private func handleUpNextTick(_ remaining: Double) {
        guard autoplayEnabled, !upNextCancelled else { return }
        if upNext == nil, let next = queuedNext {
            log.info("Up Next window: showing \(next.id)")
            upNext = next
        }
        upNextCountdown = max(0, Int(remaining.rounded()))
    }

    /// Hide the Up Next card/actions and keep the current video playing to its
    /// end (without starting the next one).
    private func cancelUpNext() {
        upNextCancelled = true
        upNext = nil
        upNextCountdown = nil
    }

    /// Playback finished. When auto-advance is off, close the player: no Up
    /// Next card, no manual prompt. Otherwise honor the card already on screen
    /// (advancing to it), or resolve the next post and advance.
    private func handlePlaybackEnded() async {
        resumeProgressStamp = UUID()   // finished — re-read progress
        NotificationCenter.default.post(name: .playbackDidFinish, object: nil)
        log.info("Playback ended: source=\(effectiveAutoplaySource.rawValue) autoplay=\(autoplayEnabled) collectionID=\(collectionID ?? "nil") upNext=\(upNext?.id ?? "nil") cancelled=\(upNextCancelled)")

        guard autoplayEnabled else {
            log.info("Playback ended: autoplay off — closing player")
            playbackSource = nil
            return
        }

        if upNextCancelled {
            playbackSource = nil
            return
        }

        let resolved: Post?
        if let upNext {
            resolved = upNext
        } else if let queuedNext {
            resolved = queuedNext
        } else {
            resolved = await resolveNext()
        }
        guard let next = resolved else {
            playbackSource = nil
            return
        }
        await playNext(next)
    }

    /// Whether automatic advance is enabled for where this post was opened.
    /// Collections always use the Collections preference, even when the post
    /// was opened through a creator/search route.
    private var autoplayEnabled: Bool {
        ContentPreferences.shared.autoplayEnabled(for: effectiveAutoplaySource)
    }

    /// Collections always use the Collections preference, even when the post
    /// was opened through a creator/search route.
    private var effectiveAutoplaySource: AutoplaySource {
        collectionID == nil ? autoplaySource : .collections
    }

    /// Resolve the post to play after this one: the next card in the shelf we
    /// came from, else the next episode in the collection, else the creator's
    /// next feed post. A supplied shelf `queue` is authoritative — even when it
    /// yields nothing, we never fall back to the creator's feed.
    private func resolveNext() async -> Post? {
        if let collectionID {
            return await nextEpisode(in: collectionID)
        }
        if let queue {
            return await nextInShelfQueue(queue)
        }
        guard let campaignID = campaign?.id else { return nil }
        return await UpNextResolver.next(after: currentPostID, campaignID: campaignID)
    }

    /// The next playable card to the right in the shelf playback started from,
    /// skipping finished and non-playable cards. Playability is checked against
    /// the full post document rather than the shelf listing's metadata, which
    /// can omit `post_type` or `current_user_can_view`. Returns nil at the end
    /// of the shelf — deliberately no fallback to the creator feed.
    private func nextInShelfQueue(_ queue: [String]) async -> Post? {
        let candidates = UpNextResolver.candidatesAfter(
            currentPostID,
            in: queue,
            isFinished: { PlaybackProgressStore.shared.progress(for: $0)?.isFinished == true }
        )
        guard !candidates.isEmpty else {
            log.info("Up Next: no next shelf card after \(currentPostID) in queue of \(queue.count)")
            return nil
        }

        for nextID in candidates {
            guard let doc = try? await PatreonClient.shared.post(id: nextID) else {
                log.info("Up Next: failed to fetch shelf neighbor \(nextID)")
                continue
            }
            guard doc.data.attributes.currentUserCanView != false,
                  UpNextResolver.isPlayable(doc.data)
                    || MediaPlaybackResolver.resolve(from: doc) != nil
            else {
                log.info("Up Next: skipping non-playable shelf neighbor \(nextID)")
                continue
            }
            log.info("Up Next: shelf neighbor \(nextID)")
            return doc.data
        }
        log.info("Up Next: no playable shelf card after \(currentPostID)")
        return nil
    }

    /// Resolve the next post up front so the card appears instantly.
    private func preloadNext() async {
        upNextCancelled = false
        queuedNext = await resolveNext()
        log.info("Preloaded up next: \(queuedNext?.id ?? "none")")
    }

    /// The immediate next playable episode after the one playing, in the
    /// collection's oldest→newest order (the order the Episodes strip shows).
    /// Fetches and caches the collection if it isn't cached yet.
    private func nextEpisode(in collectionID: String) async -> Post? {
        var posts = CollectionPostsCache.shared.posts(for: collectionID) ?? []
        if posts.isEmpty {
            guard let doc = try? await PatreonClient.shared.collection(id: collectionID) else {
                log.info("Up Next: collection \(collectionID) not cached and fetch failed")
                return nil
            }
            posts = doc.data.orderedPosts(from: doc.included ?? [])
            CollectionPostsCache.shared.store(collection: doc.data, posts: posts)
        }

        let oldestFirst = Array(posts.reversed())
        guard let index = oldestFirst.firstIndex(where: { $0.id == currentPostID }) else {
            log.info("Up Next: current \(currentPostID) not found among \(oldestFirst.count) episodes")
            return nil
        }
        let next = oldestFirst.dropFirst(index + 1).first { UpNextResolver.isPlayable($0) }
        log.info("Up Next: index \(index)/\(oldestFirst.count) -> \(next?.id ?? "none")")
        return next
    }

    /// Advance to the queued post: swap the detail view's subject and start
    /// playback with a freshly fetched URL (Mux tokens are ephemeral).
    private func playNext(_ next: Post) async {
        upNext = nil
        upNextCountdown = nil
        queuedNext = nil
        currentPostID = next.id
        post = next            // provisional; prepareAndPlay refreshes the full doc
        heroImageURL = next.attributes.posterImageURL
        videoDuration = nil
        resumeProgressStamp = UUID()

        await prepareAndPlay()
    }

    /// Surface a playback error via the alert. If the player cover is still on
    /// screen, dismiss it first and defer the alert to the cover's `onDismiss`
    /// — presenting an alert over a live full-screen cover is rejected by UIKit.
    private func presentPlaybackError(_ message: String) {
        if playbackSource != nil {
            pendingPlaybackError = message
            playbackSource = nil
        } else {
            playbackErrorMessage = message
        }
    }

    /// Clear any saved progress and play from the start.
    private func startOver() {
        PlaybackProgressStore.shared.clear(postID: currentPostID)
        resumeProgressStamp = UUID()
        Task { await prepareAndPlay() }
    }

    /// Re-fetch post on play so Mux HLS tokens are fresh (~24h expiry).
    private func prepareAndPlay() async {
        // The same video may already be floating in Picture in Picture: bring
        // that instance back instead of opening a second player (and a second
        // audio track) from the start.
        if PictureInPictureSession.shared.canRestore(postID: currentPostID) {
            PictureInPictureSession.shared.requestFullScreen()
            return
        }
        // Playing anything else replaces whatever is floating in PiP.
        PictureInPictureSession.shared.finish()

        isPreparingPlayback = true
        defer { isPreparingPlayback = false }

        do {
            let doc = try await PatreonClient.shared.post(id: currentPostID)
            apply(document: doc)
            guard let source = MediaPlaybackResolver.resolve(from: doc) else {
                // The detail view is still showing (post != nil), so surface
                // this via the playback alert rather than errorMessage, which
                // only renders when the whole page failed to load.
                presentPlaybackError(L10n.string("No playable media URL was returned for this post."))
                mediaURL = nil
                return
            }
            mediaURL = source.url
            log.info("Starting playback host=\(source.url.host() ?? "?") ext=\(source.url.pathExtension)")
            playbackSource = source
            // Resolve the next post up front so the Up Next card is instant.
            // Skip it entirely with auto-advance off: nothing will be shown or
            // played next, so there's no reason to spend a request.
            if autoplayEnabled {
                Task { await preloadNext() }
            } else {
                queuedNext = nil
                upNext = nil
                upNextCountdown = nil
            }
        } catch {
            presentPlaybackError(
                (error as? PatreonError)?.errorDescription ?? error.localizedDescription
            )
        }
    }
}
