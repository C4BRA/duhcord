import AppKit
import DuhcordCore

/// What the left column has selected: the DM list or a guild.
enum Place: Hashable {
    case directMessages
    case guild(Snowflake)
}

/// Container root VC hosting the 4-column NSSplitViewController (Servers | Channels | Messages | Collapsible Inspector)
/// plus the floating translucent bottom-left Account Dock (`UI-2`) anchored smoothly across the left columns.
@MainActor
private final class MainRootViewController: NSViewController {
    let split: NSSplitViewController
    let accountBar: AccountBar
    private let channelView: NSView

    init(split: NSSplitViewController, accountBar: AccountBar, channelView: NSView) {
        self.split = split
        self.accountBar = accountBar
        self.channelView = channelView
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()
        addChild(split)
        split.view.translatesAutoresizingMaskIntoConstraints = false
        accountBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split.view)
        root.addSubview(accountBar)

        NSLayoutConstraint.activate([
            split.view.topAnchor.constraint(equalTo: root.topAnchor),
            split.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            accountBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            accountBar.trailingAnchor.constraint(equalTo: channelView.trailingAnchor, constant: -8),
            accountBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])
        view = root
    }

    @objc func toggleSidebar(_ sender: Any?) {
        split.toggleSidebar(sender)
    }
}

/// Center split column container seamlessly switching between standard `MessagesViewController`
/// (with optional Forum back breadcrumb) and `ForumViewController` (`C-05`).
@MainActor
private final class CenterContentViewController: NSViewController {
    var onBackToForum: ((Snowflake) -> Void)?

    let messagesVC: MessagesViewController
    let forumVC: ForumViewController

    private let breadcrumbBar = NSVisualEffectView()
    private let backButton = NSButton(title: "← Back to Forum", target: nil, action: nil)
    private let messagesContainer = NSView()
    private var parentForumID: Snowflake?
    private var messagesTopToRoot: NSLayoutConstraint!
    private var messagesTopToBar: NSLayoutConstraint!

    init(messagesVC: MessagesViewController, forumVC: ForumViewController) {
        self.messagesVC = messagesVC
        self.forumVC = forumVC
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()

        breadcrumbBar.material = .titlebar
        breadcrumbBar.blendingMode = .withinWindow
        breadcrumbBar.isHidden = true
        backButton.bezelStyle = .recessed
        backButton.controlSize = .small
        backButton.target = self
        backButton.action = #selector(backClicked)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        breadcrumbBar.addSubview(backButton)
        breadcrumbBar.addSubview(sep)

        addChild(messagesVC)
        addChild(forumVC)
        [breadcrumbBar, messagesContainer, forumVC.view].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        messagesVC.view.translatesAutoresizingMaskIntoConstraints = false
        messagesContainer.addSubview(messagesVC.view)
        forumVC.view.isHidden = true

        messagesTopToRoot = messagesContainer.topAnchor.constraint(equalTo: root.topAnchor)
        messagesTopToBar = messagesContainer.topAnchor.constraint(equalTo: breadcrumbBar.bottomAnchor)

        NSLayoutConstraint.activate([
            breadcrumbBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            breadcrumbBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            breadcrumbBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            breadcrumbBar.heightAnchor.constraint(equalToConstant: 32),

            backButton.leadingAnchor.constraint(equalTo: breadcrumbBar.leadingAnchor, constant: 12),
            backButton.centerYAnchor.constraint(equalTo: breadcrumbBar.centerYAnchor),
            sep.leadingAnchor.constraint(equalTo: breadcrumbBar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: breadcrumbBar.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: breadcrumbBar.bottomAnchor),

            messagesTopToRoot,
            messagesContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            messagesContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            messagesContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            messagesVC.view.topAnchor.constraint(equalTo: messagesContainer.topAnchor),
            messagesVC.view.leadingAnchor.constraint(equalTo: messagesContainer.leadingAnchor),
            messagesVC.view.trailingAnchor.constraint(equalTo: messagesContainer.trailingAnchor),
            messagesVC.view.bottomAnchor.constraint(equalTo: messagesContainer.bottomAnchor),

            forumVC.view.topAnchor.constraint(equalTo: root.topAnchor),
            forumVC.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            forumVC.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            forumVC.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }

    func showForum(channelID: Snowflake) {
        parentForumID = nil
        breadcrumbBar.isHidden = true
        messagesTopToBar.isActive = false
        messagesTopToRoot.isActive = true
        messagesContainer.isHidden = true
        forumVC.view.isHidden = false
        forumVC.show(channelID: channelID)
    }

    func showMessages(forumParent: Channel? = nil) {
        forumVC.view.isHidden = true
        messagesContainer.isHidden = false
        if let forumParent {
            parentForumID = forumParent.id
            backButton.title = "← Back to #\(forumParent.displayName)"
            breadcrumbBar.isHidden = false
            messagesTopToRoot.isActive = false
            messagesTopToBar.isActive = true
        } else {
            parentForumID = nil
            breadcrumbBar.isHidden = true
            messagesTopToBar.isActive = false
            messagesTopToRoot.isActive = true
        }
    }

    @objc private func backClicked() {
        if let id = parentForumID { onBackToForum?(id) }
    }
}

/// The native macOS window: Server sidebar, Channel list, Messages, and Collapsible Trailing Inspector
/// (Members / Pinned Messages / Private Security), with a floating translucent bottom-left Account Dock
/// and a unified Apple HIG toolbar.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, NSToolbarDelegate,
                                  NSSearchFieldDelegate {
    let session: DiscordSession
    let voice: VoiceController
    private let split = NSSplitViewController()
    private let guildList: GuildListViewController
    private let channelList: ChannelListViewController
    private let messages: MessagesViewController
    private let forum: ForumViewController
    private let centerContent: CenterContentViewController
    private let inspector: InspectorViewController
    private let inspectorItem: NSSplitViewItem
    private let accountBar = AccountBar()
    private var audioPopover: NSPopover?
    private var switcher: QuickSwitcher?
    private var voiceDetails: VoiceDetailsWindowController?
    private var screenEncoder: ScreenCaptureEncoder?
    private var streamViewer: StreamViewerWindowController?
    private var serverSettingsWindows: [Snowflake: ServerSettingsWindowController] = [:]
    private var channelSettingsWindows: [Snowflake: ChannelSettingsWindowController] = [:]
    private var friendsWindow: FriendsWindowController?
    private var inboxPopover: NSPopover?
    private let profiles: ProfileController
    private let ownStatus: OwnStatus
    private var accountPopover: NSPopover?
    let privateChat: PrivateChatController
    let privateV4: PrivateV4Controller
    let uploadManager: UploadManager
    /// Standard / Private, for the DM on screen.
    private var privateModeItem: NSToolbarItemGroup?
    private var privateSecurityItem: NSToolbarItem?
    private var membersToolbarItem: NSToolbarItem?
    private var pinsToolbarItem: NSToolbarItem?
    private var callToolbarItem: NSToolbarItem?
    private var inboxToolbarItem: NSToolbarItem?
    private var ringingCallChannelID: Snowflake?
    /// The toolbar's search field: finds messages in the conversation on screen (⌘F).
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .search)
    private let connectionLock = ConnectionLock()

    var canAttachImages: Bool { messages.canAttachImages }

    private var place: Place = .directMessages
    private var lastChannel: [Place: Snowflake] = [:]

    /// The info bar under the toolbar, for things that need attention (like Safari's and Mail's).
    private let banner = BannerView()
    private let bannerAccessory = NSTitlebarAccessoryViewController()
    private struct BannerContent {
        let text: String
        let tone: BannerView.Tone
        let action: String?
        let handler: (() -> Void)?
    }
    private var bannerContent: BannerContent?
    private var offlineRetry: (() -> Void)?
    private var status: String?
    private var updateHandler: (() -> Void)?

    init(session: DiscordSession) {
        self.session = session
        voice = VoiceController(session: session)
        guildList = GuildListViewController(store: session.store)
        channelList = ChannelListViewController(store: session.store, voice: voice)
        messages = MessagesViewController(session: session)
        forum = ForumViewController(session: session)
        centerContent = CenterContentViewController(messagesVC: messages, forumVC: forum)
        profiles = ProfileController(session: session)
        ownStatus = OwnStatus(session: session, initialStatus: AccountStore.lastStatus(for: AccountStore.currentID))
        privateChat = PrivateChatController(session: session)
        privateV4 = PrivateV4Controller(session: session)
        uploadManager = UploadManager(rest: session.rest, premiumTypeProvider: { [weak session] in
            session?.store.premiumType
        })
        inspector = InspectorViewController(session: session, privateV4: privateV4, uploadManager: uploadManager)

        let sidebar = NSSplitViewItem(sidebarWithViewController: guildList)
        sidebar.minimumThickness = 175
        sidebar.maximumThickness = 290
        sidebar.canCollapse = true

        let channelItem = NSSplitViewItem(contentListWithViewController: channelList)
        channelItem.minimumThickness = 232
        channelItem.maximumThickness = 340

        let messageItem = NSSplitViewItem(viewController: centerContent)
        messageItem.minimumThickness = 380

        if #available(macOS 14, *) {
            inspectorItem = NSSplitViewItem(inspectorWithViewController: inspector)
            inspectorItem.minimumThickness = 240
            inspectorItem.maximumThickness = 320
        } else {
            inspectorItem = NSSplitViewItem(viewController: inspector)
            inspectorItem.minimumThickness = 240
            inspectorItem.maximumThickness = 320
            inspectorItem.canCollapse = true
        }
        inspectorItem.isCollapsed = !Settings.inspectorVisible

        [sidebar, channelItem, messageItem, inspectorItem].forEach(split.addSplitViewItem)

        let rootVC = MainRootViewController(split: split, accountBar: accountBar, channelView: channelList.view)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Duhcord"
        window.contentViewController = rootVC
        window.toolbarStyle = .unified
        window.autorecalculatesKeyViewLoop = true
        window.setContentSize(NSSize(width: 1240, height: 740))
        window.setFrameAutosaveName("DuhcordMain")
        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "DuhcordMain")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        bannerAccessory.layoutAttribute = .bottom
        bannerAccessory.view = banner
        bannerAccessory.isHidden = true
        window.addTitlebarAccessoryViewController(bannerAccessory)

        wireCallbacks()
        NotificationCenter.default.addObserver(self, selector: #selector(updateDockBadge), name: Settings.didChange, object: nil)
        inspector.setVisible(!inspectorItem.isCollapsed)
        refreshAccount()
        refreshAccountControls()
        ownStatus.refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func wireCallbacks() {
        // Floating AccountBar callbacks
        accountBar.onShowAccount = { [weak self] anchor in self?.showAccountCard(from: anchor) }
        accountBar.onMute = { [weak self] in self?.voice.toggleMute() }
        accountBar.onDeafen = { [weak self] in self?.voice.toggleDeafen() }
        accountBar.onInputOptions = { [weak self] anchor in self?.showAudioOptions(input: true, from: anchor) }
        accountBar.onOutputOptions = { [weak self] anchor in self?.showAudioOptions(input: false, from: anchor) }

        // Guild sidebar callbacks
        guildList.onSelect = { [weak self] place in self?.select(place: place) }
        guildList.onOpenFriends = { [weak self] in self?.showFriends(nil) }
        guildList.onMarkAllRead = { [weak self] place in
            switch place {
            case .directMessages: self?.session.markAllRead(guildID: nil)
            case .guild(let id): self?.session.markAllRead(guildID: id)
            }
        }
        guildList.onOpenServerSettings = { [weak self] gid in self?.openServerSettings(guildID: gid) }
        guildList.onCreateChannel = { [weak self] gid, catID, isCat in
            self?.presentCreateChannelSheet(guildID: gid, categoryID: catID, creatingCategory: isCat)
        }
        guildList.onInviteToGuild = { [weak self] gid in self?.presentInviteForGuild(gid) }
        guildList.onEditNickname = { [weak self] gid in self?.presentEditNicknameSheet(guildID: gid) }
        guildList.onLeaveGuild = { [weak self] gid in self?.confirmLeaveGuild(gid) }
        guildList.onAddServer = { [weak self] in self?.showCreateOrJoinServer(nil) }
        guildList.onMuteGuild = { [weak self] gid, muted, seconds in
            self?.session.setGuildMuted(gid, muted: muted, durationSeconds: seconds)
        }
        guildList.onSetGuildNotifications = { [weak self] gid, level in
            self?.session.setGuildNotificationLevel(gid, level: level)
        }

        // Channel list callbacks
        channelList.onSelect = { [weak self] channelID in self?.select(channelID: channelID) }
        channelList.onJoinVoice = { [weak self] channel in self?.voice.join(channel) }
        channelList.onShowVoiceDetails = { [weak self] in self?.showVoiceDetails() }
        channelList.onShowProfile = { [weak self] userID, guildID, rect, view in
            self?.profiles.showCard(userID: userID, guildID: guildID, relativeTo: rect, of: view)
        }
        channelList.onMessageUser = { [weak self] userID in self?.openDM(with: userID) }
        channelList.onMarkRead = { [weak self] channelID in self?.session.markRead(channelID: channelID) }
        channelList.onMarkGuildRead = { [weak self] gid in self?.session.markAllRead(guildID: gid) }
        channelList.onMissingNames = { [weak session] guildID, userIDs in
            session?.requestMemberNames(guildID: guildID, userIDs: userIDs)
        }
        channelList.onOpenServerSettings = { [weak self] gid in self?.openServerSettings(guildID: gid) }
        channelList.onOpenPrivateSecurity = { [weak self] in self?.openInspector(mode: .privateSecurity) }
        channelList.onCreateChannel = { [weak self] gid, catID, isCat in
            self?.presentCreateChannelSheet(guildID: gid, categoryID: catID, creatingCategory: isCat)
        }
        channelList.onEditChannel = { [weak self] chID in self?.openChannelSettings(channelID: chID) }
        channelList.onDeleteChannel = { [weak self] chID in self?.confirmDeleteChannel(chID) }
        channelList.onInviteToChannel = { [weak self] chID in self?.presentInviteSheet(channelID: chID) }
        channelList.onInviteToGuild = { [weak self] gid in self?.presentInviteForGuild(gid) }
        channelList.onEditServerNickname = { [weak self] gid in self?.presentEditNicknameSheet(guildID: gid) }
        channelList.onLeaveGuild = { [weak self] gid in self?.confirmLeaveGuild(gid) }
        channelList.onReorderChannels = { [weak self] gid, updates in self?.reorderChannels(guildID: gid, updates: updates) }
        channelList.onOpenVoiceChat = { [weak self] chID in self?.select(channelID: chID) }
        channelList.onMuteGuild = { [weak self] gid, muted, seconds in
            self?.session.setGuildMuted(gid, muted: muted, durationSeconds: seconds)
        }
        channelList.onSetGuildNotifications = { [weak self] gid, level in
            self?.session.setGuildNotificationLevel(gid, level: level)
        }
        channelList.onMuteChannel = { [weak self] chID, gid, muted, seconds in
            self?.session.setChannelMuted(chID, in: gid, muted: muted, durationSeconds: seconds)
        }
        channelList.onSetChannelNotifications = { [weak self] chID, gid, level in
            self?.session.setChannelNotificationLevel(chID, in: gid, level: level)
        }
        channelList.onCreateGroupDM = { [weak self] in self?.showCreateGroupDM(nil) }
        channelList.onAddGroupDMRecipient = { [weak self] cid in self?.presentAddGroupDMRecipient(channelID: cid) }
        channelList.onRenameGroupDM = { [weak self] cid in self?.presentRenameGroupDM(channelID: cid) }
        channelList.onCloseOrLeaveDM = { [weak self] cid in self?.confirmCloseOrLeaveDM(channelID: cid) }
        channelList.onVoiceModMute = { [weak self] uid, gid, muted in
            self?.performVoiceMod { try await self?.session.rest.updateMember(uid, in: gid, mute: muted) }
        }
        channelList.onVoiceModDeafen = { [weak self] uid, gid, deaf in
            self?.performVoiceMod { try await self?.session.rest.updateMember(uid, in: gid, deaf: deaf) }
        }
        channelList.onVoiceModMove = { [weak self] uid, gid, targetChID in
            self?.performVoiceMod { try await self?.session.rest.updateMember(uid, in: gid, voiceChannelID: .some(targetChID)) }
        }
        channelList.onShareScreen = { [weak self] in self?.toggleScreenShare() }
        channelList.onWatchStream = { [weak self] key, name in self?.watchStream(streamKey: key, streamerName: name) }
        channelList.isPrivateE2EEChannel = { [weak self] chID in
            self?.privateV4.isChannelPrivate(chID) == true
        }

        // Forum browser callbacks (`C-05`)
        forum.onOpenPost = { [weak self] postID in self?.select(channelID: postID) }
        centerContent.onBackToForum = { [weak self] forumID in self?.select(channelID: forumID) }

        // Inspector callbacks
        inspector.onShowProfile = { [weak self] userID, guildID, rect, view in
            self?.profiles.showCard(userID: userID, guildID: guildID, relativeTo: rect, of: view)
        }
        inspector.onMessageUser = { [weak self] userID in self?.openDM(with: userID) }
        inspector.onMentionUser = { [weak self] userID in self?.messages.insertMention(userID: userID) }
        inspector.onJumpToMessage = { [weak self] msgID in self?.messages.jumpToMessage(msgID) }
        inspector.onOpenChannel = { [weak self] chID in self?.jump(to: chID) }
        inspector.onJumpToSearchResult = { [weak self] chID, msgID in
            guard let self else { return }
            self.jump(to: chID)
            self.messages.jumpToMessage(msgID)
        }
        inspector.onAddGroupDMRecipient = { [weak self] cid in self?.presentAddGroupDMRecipient(channelID: cid) }
        inspector.onRemoveGroupDMRecipient = { [weak self] cid, uid in
            Task { @MainActor [weak self] in
                do {
                    try await self?.session.rest.removeGroupDMRecipient(channelID: cid, userID: uid)
                } catch {
                    self?.showVoiceProblem(title: "Couldn't remove member", detail: error.localizedDescription)
                }
            }
        }

        // Own status & Profiles
        ownStatus.onChange = { [weak self] in self?.refreshAccount() }
        messages.onShowProfile = { [weak self] userID, guildID, rect, view in
            self?.profiles.showCard(userID: userID, guildID: guildID, relativeTo: rect, of: view)
        }
        messages.onJumpToChannel = { [weak self] chID in self?.jump(to: chID) }
        profiles.isLocked = { [weak self] in self?.isLocked ?? false }
        profiles.isDirectMessagePrivateOrLocked = { [weak self] userID in
            guard let self else { return false }
            if self.privateChat.keychainLocked || self.privateV4.vaultLocked { return true }
            guard let dm = self.session.store.privateChannels.first(where: {
                $0.kind == .dm && $0.recipients?.first?.id == userID
            }) else { return false }
            if self.privateV4.isChannelPrivate(dm.id) || self.privateV4.mustBlockPlaintext(in: dm.id) {
                return true
            }
            return self.privateChat.mode(for: dm.id) != .standard
        }
        profiles.onOpenGuild = { [weak self] guildID in
            self?.select(place: .guild(guildID))
            self?.window?.makeKeyAndOrderFront(nil)
        }
        profiles.onOpenDM = { [weak self] userID in self?.openDM(with: userID) }
        profiles.onEditProfile = { [weak self] gid in self?.presentEditProfileSheet(guildID: gid) }

        // Global & local voice keybinds (`P-04`, `V-03`)
        GlobalKeybindManager.shared.onToggleMute = { [weak self] in self?.voice.toggleMute() }
        GlobalKeybindManager.shared.onToggleDeafen = { [weak self] in self?.voice.toggleDeafen() }
        GlobalKeybindManager.shared.onPushToTalkChanged = { [weak self] active in
            self?.voice.setPushToTalkActive(active)
        }
        GlobalKeybindManager.shared.start()

        // Private v3 / v4 / Uploads
        messages.privateChat = privateChat
        messages.privateV4 = privateV4
        messages.uploadManager = uploadManager
        PrivateImageLoader.shared.refreshURL = { [rest = session.rest] url in
            try? await rest.refreshAttachmentURLsCached([url])[url]
        }
        privateChat.onChange = { [weak self] channelID in
            guard let self else { return }
            if channelID == nil || channelID == self.session.store.focusedChannelID { self.messages.privateChanged() }
            self.refreshPrivateModeItem()
        }
        privateV4.onChange = { [weak self] channelID in
            guard let self else { return }
            if channelID == nil || channelID == self.session.store.focusedChannelID {
                self.messages.privateChanged()
                self.inspector.privateDidUpdate()
            }
            self.channelList.reload()
            self.refreshPrivateModeItem()
        }
        uploadManager.onUpdate = { [weak self] _, _ in
            self?.inspector.privateDidUpdate()
        }

        // Voice
        voice.onChange = { [weak self] in
            guard let self else { return }
            self.channelList.voiceChanged()
            self.refreshAccountControls()
            self.refreshVoiceToolbar()
            if !self.voice.isInCall {
                self.voiceDetails?.close()
                self.stopScreenShareAndViewer(notifyVoice: false)
            }
        }
        voice.onProblem = { [weak self] title, detail in self?.showVoiceProblem(title: title, detail: detail) }
        voice.onStreamChange = { [weak self] in
            guard let self else { return }
            self.channelList.voiceChanged()
            switch self.voice.streamStatus {
            case .idle:
                self.stopScreenShareAndViewer(notifyVoice: false)
            case .connecting:
                self.streamViewer?.updateConnection(connected: false, endToEndEncrypted: false)
            case .live(_, let isHosting, let e2ee):
                if isHosting && e2ee {
                    self.screenEncoder?.requestKeyframe()
                }
                self.streamViewer?.updateConnection(connected: true, endToEndEncrypted: e2ee)
            }
        }
        voice.onStreamVideoFrame = { [weak self] _, annexB, timestamp, _ in
            self?.streamViewer?.enqueueRemoteAnnexB(annexB, timestamp: timestamp)
        }

        // Store events
        session.store.onChange = { [weak self] change in self?.handle(change) }
        session.store.onRawMessage = { [weak self] message in
            self?.privateChat.ingest(message)
            self?.privateV4.ingest(message)
        }
        session.store.onMessagesDeleted = { [weak self] channelID, ids in
            self?.privateChat.handleDeleted(channelID: channelID, ids: ids)
            self?.privateV4.handleDeleted(channelID: channelID, ids: ids)
        }
        session.store.onChannelRecipientsChanged = { [weak self] channelID, userID, added in
            if !added { self?.privateV4.handleGroupDMRecipientRemoved(channelID: channelID, removedUserID: userID) }
        }
        session.store.onRolesOrMemberUpdated = { [weak self] guildID in
            self?.privateV4.handleRolesUpdated(guildID: guildID)
        }
        session.store.onPinsUpdated = { [weak self] channelID in
            self?.privateV4.bootstrapFromPins(in: channelID)
        }
    }

    func reload() {
        privateV4.unlockIfNeeded()
        guildList.reload()
        select(place: place)
        updateDockBadge()
        ownStatus.refresh()
        refreshAccount()
    }

    // MARK: - Account Dock & Popovers

    private func refreshAccount() {
        accountBar.update(user: session.store.me, choice: ownStatus.choice, customStatus: ownStatus.customStatus)
        refreshAccountControls()
        guard accountPopover?.isShown == true,
              let card = accountPopover?.contentViewController as? AccountCardViewController else { return }
        DispatchQueue.main.async { card.render() }
    }

    private func refreshAccountControls() {
        accountBar.updateAudio(muted: voice.muted, deafened: voice.deafened,
                               serverMuted: voice.serverMuted, serverDeafened: voice.serverDeafened)
    }

    private func showAudioOptions(input: Bool, from anchor: NSView) {
        accountPopover?.close()
        audioPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = AudioOptionsViewController(input: input)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        audioPopover = popover
    }

    private func showAccountCard(from anchor: NSView) {
        audioPopover?.close()
        let card: AccountCardViewController
        if let existing = accountPopover?.contentViewController as? AccountCardViewController {
            card = existing
        } else {
            let created = AccountCardViewController(session: session, status: ownStatus, profiles: profiles)
            created.onOpenProfile = { [weak self] in
                self?.accountPopover?.close()
                guard let id = self?.session.store.me?.id else { return }
                self?.profiles.showFullProfile(userID: id, guildID: nil)
            }
            created.onEditProfile = { [weak self] gid in
                self?.accountPopover?.close()
                self?.presentEditProfileSheet(guildID: gid)
            }
            created.onEditServerNickname = { [weak self] gid in
                self?.accountPopover?.close()
                self?.presentEditNicknameSheet(guildID: gid)
            }
            let popover = NSPopover()
            popover.behavior = .transient
            popover.contentViewController = created
            accountPopover = popover
            card = created
        }
        if case .guild(let gid) = place {
            card.currentGuildID = gid
        } else {
            card.currentGuildID = nil
        }
        card.render()
        accountPopover?.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    // MARK: - Server & Channel Management Windows / Sheets (`UI-1`, `UI-3`)

    private func openServerSettings(guildID: Snowflake, pane: ServerSettingsWindowController.Pane = .overview) {
        if let existing = serverSettingsWindows[guildID] {
            existing.selectPane(pane)
            existing.showWindow(nil)
            return
        }
        let controller = ServerSettingsWindowController(guildID: guildID, session: session, initialPane: pane)
        controller.onClose = { [weak self] in self?.serverSettingsWindows[guildID] = nil }
        controller.onOpenPrivateGovernance = { [weak self] in
            self?.window?.makeKeyAndOrderFront(nil)
            self?.openInspector(mode: .privateSecurity)
        }
        controller.onCreateInvite = { [weak self] chID in self?.presentInviteSheet(channelID: chID) }
        serverSettingsWindows[guildID] = controller
        controller.showWindow(nil)
    }

    private func openChannelSettings(channelID: Snowflake) {
        if let existing = channelSettingsWindows[channelID] {
            existing.showWindow(nil)
            return
        }
        let controller = ChannelSettingsWindowController(channelID: channelID, session: session)
        controller.onClose = { [weak self] in self?.channelSettingsWindows[channelID] = nil }
        channelSettingsWindows[channelID] = controller
        controller.showWindow(nil)
    }

    private func presentCreateChannelSheet(guildID: Snowflake, categoryID: Snowflake?, creatingCategory: Bool) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = CreateChannelSheetController(guildID: guildID, categoryID: categoryID,
                                                 creatingCategory: creatingCategory, session: session)
        parentVC.presentAsSheet(sheet)
    }

    private func presentInviteSheet(channelID: Snowflake) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = InviteSheetController(channelID: channelID, session: session)
        parentVC.presentAsSheet(sheet)
    }

    private func presentInviteForGuild(_ guildID: Snowflake) {
        let targetID: Snowflake?
        if let focused = session.store.focusedChannelID,
           session.store.channel(focused)?.guildId == guildID,
           session.store.canCreateInvite(in: focused) {
            targetID = focused
        } else {
            targetID = session.store.channelList(guildID: guildID).compactMap { item -> Snowflake? in
                switch item {
                case .channel(let c), .voiceChannel(let c):
                    return session.store.canCreateInvite(in: c.id) ? c.id : nil
                case .category:
                    return nil
                }
            }.first
        }
        guard let targetID else { NSSound.beep(); return }
        presentInviteSheet(channelID: targetID)
    }

    private func presentEditNicknameSheet(guildID: Snowflake) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = EditNicknameSheetController(guildID: guildID, session: session)
        parentVC.presentAsSheet(sheet)
    }

    private func confirmDeleteChannel(_ channelID: Snowflake) {
        guard let window, let ch = session.store.channel(channelID) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(ch.displayName)”?"
        alert.informativeText = "This permanently deletes the \(ch.kind == .category ? "category" : "channel") for everyone."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.deleteChannel(channelID)
                } catch {
                    self.showVoiceProblem(title: "Couldn't delete channel", detail: error.localizedDescription)
                }
            }
        }
    }

    private func confirmLeaveGuild(_ guildID: Snowflake) {
        guard let window, let guild = session.store.guilds[guildID] else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Leave “\(guild.name)”?"
        alert.informativeText = "You won't be able to rejoin unless you receive a new invite."
        alert.addButton(withTitle: "Leave Server").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.leaveGuild(guildID)
                } catch {
                    self.showVoiceProblem(title: "Couldn't leave server", detail: error.localizedDescription)
                }
            }
        }
    }

    private func reorderChannels(guildID: Snowflake, updates: [RESTClient.ChannelPositionUpdate]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.rest.reorderChannels(in: guildID, updates: updates)
            } catch {
                self.channelList.reload()
                self.showVoiceProblem(title: "Couldn't reorder channels", detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Collapsible Trailing Inspector (`UI-4`, `M-08`)

    private func toggleInspector(mode: InspectorViewController.Mode) {
        if !inspectorItem.isCollapsed && inspector.mode == mode {
            setInspectorVisible(false)
        } else {
            openInspector(mode: mode)
        }
    }

    private func openInspector(mode: InspectorViewController.Mode) {
        inspector.showMode(mode)
        setInspectorVisible(true)
    }

    private func setInspectorVisible(_ visible: Bool) {
        inspectorItem.animator().isCollapsed = !visible
        Settings.inspectorVisible = visible
        inspector.setVisible(visible)
    }

    @objc func toggleMembersInspector(_ sender: Any?) { toggleInspector(mode: .members) }
    @objc func togglePinsInspector(_ sender: Any?) { toggleInspector(mode: .pins) }
    @objc func toggleThreadsInspector(_ sender: Any?) { toggleInspector(mode: .threads) }
    @objc func showPrivateGovernance(_ sender: Any?) { toggleInspector(mode: .privateSecurity) }

    @objc func showCreateOrJoinServer(_ sender: Any?) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = CreateOrJoinServerSheetController(session: session)
        parentVC.presentAsSheet(sheet)
    }

    @objc func showFriends(_ sender: Any?) {
        if let existing = friendsWindow {
            existing.reload()
            existing.showWindow(nil)
            return
        }
        let fc = FriendsWindowController(session: session)
        fc.onClose = { [weak self] in self?.friendsWindow = nil }
        fc.onOpenDM = { [weak self] uid in self?.openDM(with: uid) }
        fc.onStartCall = { [weak self] uid in
            guard let self else { return }
            self.session.directMessageChannel(with: uid) { [weak self] chID in
                guard let self, let chID else { return }
                self.select(place: .directMessages)
                self.select(channelID: chID)
                self.voice.joinDMCall(channelID: chID, ring: true)
            }
        }
        friendsWindow = fc
        fc.showWindow(nil)
    }

    @objc func showEditProfile(_ sender: Any?) {
        let gid: Snowflake? = {
            if case .guild(let g) = place { return g }
            return nil
        }()
        presentEditProfileSheet(guildID: gid)
    }

    private func presentEditProfileSheet(guildID: Snowflake?) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = EditProfileSheetController(session: session, guildID: guildID)
        parentVC.presentAsSheet(sheet)
    }

    @objc func showCreateGroupDM(_ sender: Any?) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = CreateGroupDMSheetController(session: session, existingGroupID: nil)
        sheet.onCreated = { [weak self] ch in
            self?.select(place: .directMessages)
            self?.select(channelID: ch.id)
        }
        parentVC.presentAsSheet(sheet)
    }

    private func presentAddGroupDMRecipient(channelID: Snowflake) {
        guard let parentVC = window?.contentViewController else { return }
        let sheet = CreateGroupDMSheetController(session: session, existingGroupID: channelID)
        parentVC.presentAsSheet(sheet)
    }

    private func presentRenameGroupDM(channelID: Snowflake) {
        guard let window, let ch = session.store.channel(channelID) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Group DM"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = ch.name ?? ""
        field.placeholderString = ch.displayName
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] res in
            guard res == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                do {
                    let updated = try await self.session.rest.renameGroupDM(channelID: channelID, name: name.isEmpty ? nil : name)
                    self.session.store.apply(.channelUpdate(updated))
                } catch {
                    self.showVoiceProblem(title: "Couldn't rename group", detail: error.localizedDescription)
                }
            }
        }
    }

    private func confirmCloseOrLeaveDM(channelID: Snowflake) {
        guard let window, let ch = session.store.channel(channelID) else { return }
        let isGroup = ch.kind == .groupDM
        let alert = NSAlert()
        alert.alertStyle = isGroup ? .warning : .informational
        alert.messageText = isGroup ? "Leave “\(ch.displayName)”?" : "Close DM with \(ch.displayName)?"
        alert.informativeText = isGroup
            ? "You won't receive new messages from this group unless someone adds you back."
            : "This hides the DM from your sidebar without deleting message history."
        alert.addButton(withTitle: isGroup ? "Leave Group" : "Close DM").hasDestructiveAction = isGroup
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] res in
            guard res == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.rest.closeDM(channelID: channelID)
                } catch {
                    self.showVoiceProblem(title: "Couldn't close conversation", detail: error.localizedDescription)
                }
            }
        }
    }

    @objc func showInbox(_ sender: Any?) {
        inboxPopover?.close()
        let vc = InboxPopoverController(session: session)
        vc.onJumpToMessage = { [weak self] chID, msgID in
            self?.inboxPopover?.close()
            self?.jump(to: chID)
            self?.messages.jumpToMessage(msgID)
        }
        vc.onOpenChannel = { [weak self] chID in
            self?.inboxPopover?.close()
            self?.jump(to: chID)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = vc
        inboxPopover = popover
        if let anchor = (sender as? NSView) ?? inboxToolbarItem?.view ?? window?.contentView {
            let rect: NSRect
            if anchor === window?.contentView {
                rect = NSRect(x: anchor.bounds.maxX - 80, y: anchor.bounds.maxY - 2, width: 1, height: 1)
            } else {
                rect = anchor.bounds
            }
            popover.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
        }
    }

    @objc func startOrJoinDMCall(_ sender: Any?) {
        guard let chID = session.store.focusedChannelID,
              let ch = session.store.channel(chID), ch.isPrivate else { return }
        if voice.channelID == chID {
            voice.leave()
        } else {
            let active = session.store.activeDMCalls[chID] != nil
            voice.joinDMCall(channelID: chID, ring: !active)
            if ringingCallChannelID == chID {
                ringingCallChannelID = nil
                showBanner(nil)
            }
        }
    }

    // MARK: - Go Live Screen Sharing (`V-06`)

    private func toggleScreenShare() {
        if voice.streamStatus.isHosting {
            stopScreenShareAndViewer(notifyVoice: true)
            return
        }
        guard voice.isInCall, let parentVC = window?.contentViewController else { return }
        let picker = ShareScreenPickerSheetController()
        picker.onStartShare = { [weak self] config in
            self?.beginScreenShare(config: config)
        }
        parentVC.presentAsSheet(picker)
    }

    private func beginScreenShare(config: ScreenShareConfig) {
        stopScreenShareAndViewer(notifyVoice: true)
        let viewer = StreamViewerWindowController(title: config.source.label, isHosting: true)
        viewer.onTogglePause = { [weak self] paused in
            self?.screenEncoder?.setPaused(paused)
            self?.voice.setStreamPaused(paused)
        }
        viewer.onStop = { [weak self] in
            self?.stopScreenShareAndViewer(notifyVoice: true)
        }
        streamViewer = viewer
        viewer.showWindow(nil)

        let encoder = ScreenCaptureEncoder()
        encoder.onEncodedFrame = { [weak self] annexB, ts90k, isKey in
            DispatchQueue.main.async { [weak self] in
                self?.voice.sendStreamVideoFrame(annexB, timestamp: ts90k, isKeyframe: isKey)
            }
        }
        encoder.onLocalPreviewBuffer = { [weak viewer] sampleBuffer in
            let box = Handoff(value: sampleBuffer)
            DispatchQueue.main.async { [weak viewer] in
                viewer?.enqueueSampleBuffer(box.value)
            }
        }
        encoder.onError = { [weak self] message in
            DispatchQueue.main.async { [weak self] in
                self?.stopScreenShareAndViewer(notifyVoice: true)
                self?.showVoiceProblem(title: "Screen share stopped", detail: message)
            }
        }
        screenEncoder = encoder
        voice.startHostingStream(width: config.width, height: config.height, fps: config.fps)
        Task { @MainActor [weak self] in
            do {
                try await encoder.start(config: config)
            } catch {
                self?.stopScreenShareAndViewer(notifyVoice: true)
                self?.showVoiceProblem(title: "Couldn't start screen share", detail: error.localizedDescription)
            }
        }
    }

    private func watchStream(streamKey: String, streamerName: String) {
        if let parsed = StreamKey(rawValue: streamKey), voice.channelID != parsed.channelID {
            if let ch = session.store.channel(parsed.channelID), ch.isVoice {
                voice.join(ch)
            } else {
                voice.joinDMCall(channelID: parsed.channelID, ring: false)
            }
        }
        stopScreenShareAndViewer(notifyVoice: true)
        let viewer = StreamViewerWindowController(title: streamerName, isHosting: false)
        viewer.onStop = { [weak self] in
            self?.stopScreenShareAndViewer(notifyVoice: true)
        }
        streamViewer = viewer
        viewer.showWindow(nil)
        voice.watchStream(streamKey: streamKey)
    }

    private func stopScreenShareAndViewer(notifyVoice: Bool) {
        screenEncoder?.stop()
        screenEncoder = nil
        if let viewer = streamViewer {
            streamViewer = nil
            viewer.onStop = nil
            viewer.close()
        }
        if notifyVoice {
            voice.stopStream()
        }
    }

    private func performVoiceMod(_ work: @escaping () async throws -> Void) {
        Task { @MainActor [weak self] in
            do {
                try await work()
            } catch {
                self?.showVoiceProblem(title: "Voice moderation failed", detail: error.localizedDescription)
            }
        }
    }

    private func refreshCallToolbarItem() {
        guard let item = callToolbarItem else { return }
        let ch = session.store.focusedChannelID.flatMap { session.store.channel($0) }
        let isDM = ch?.isPrivate == true
        let inThisCall = isDM && voice.channelID == ch?.id
        item.isEnabled = isDM
        item.image = NSImage(systemSymbolName: inThisCall ? "phone.down.fill" : "phone.fill",
                             accessibilityDescription: inThisCall ? "Leave Call" : "Start Voice Call")
        item.toolTip = inThisCall ? "Disconnect from DM Call" : (isDM ? "Start or Join DM Voice Call" : "DM Voice Call (open a DM)")
    }

    // MARK: - Lock / Teardown

    var isLocked: Bool { connectionLock.isShown }

    func lock(title: String, detail: String, retry: @escaping () -> Void) {
        guard let window else { return }
        switcher = nil
        profiles.closeAll()
        accountPopover?.close()
        audioPopover?.close()
        inboxPopover?.close()
        friendsWindow?.close()
        voiceDetails?.close()
        stopScreenShareAndViewer(notifyVoice: false)
        serverSettingsWindows.values.forEach { $0.close() }
        channelSettingsWindows.values.forEach { $0.close() }
        PlaybackCoordinator.shared.stopAll()
        PrivateImagePreview.closeAll()
        StandardImagePreviewWindow.closeAll()
        Theme.resetRevealedSpoilers()
        PrivateImageLoader.shared.reset()
        privateChat.clearOpened()
        privateV4.lock()
        voice.leave()
        connectionLock.show(over: window, title: title, detail: detail, onRetry: retry)
    }

    func unlock() { connectionLock.hide() }

    func closeAll() {
        switcher = nil
        GlobalKeybindManager.shared.stop()
        messages.cancelAllJobs()
        profiles.closeAll()
        accountPopover?.close()
        audioPopover?.close()
        inboxPopover?.close()
        friendsWindow?.close()
        voiceDetails?.close()
        stopScreenShareAndViewer(notifyVoice: false)
        serverSettingsWindows.values.forEach { $0.close() }
        channelSettingsWindows.values.forEach { $0.close() }
        voice.leave()
        connectionLock.hide()
        PlaybackCoordinator.shared.stopAll()
        PrivateImagePreview.closeAll()
        StandardImagePreviewWindow.closeAll()
        Theme.resetRevealedSpoilers()
        PrivateImageLoader.shared.reset()
        privateChat.clearOpened()
        privateV4.lock()
        MediaView.resetRevealed()
        close()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard !isLocked else { return false }
        switch menuItem.action {
        case #selector(findInConversation(_:)):
            return session.store.focusedChannelID != nil
        case #selector(togglePrivateMessages(_:)):
            guard let channelID = session.store.focusedChannelID else { return false }
            menuItem.state = privateChat.mode(for: channelID) == .private ? .on : .off
            let status = privateChat.status(for: channelID)
            return status != .unavailable && status != .locked
        case #selector(toggleMembersInspector(_:)):
            menuItem.state = (!inspectorItem.isCollapsed && inspector.mode == .members) ? .on : .off
            return true
        case #selector(togglePinsInspector(_:)):
            menuItem.state = (!inspectorItem.isCollapsed && inspector.mode == .pins) ? .on : .off
            return session.store.focusedChannelID != nil
        case #selector(toggleThreadsInspector(_:)):
            menuItem.state = (!inspectorItem.isCollapsed && inspector.mode == .threads) ? .on : .off
            return session.store.focusedChannelID != nil
        case #selector(toggleMute(_:)):
            menuItem.title = voice.muted ? "Unmute" : "Mute"
            return true
        case #selector(toggleDeafen(_:)):
            menuItem.title = voice.deafened ? "Undeafen" : "Deafen"
            return true
        case #selector(leaveVoice(_:)):
            return voice.isInCall
        case #selector(startOrJoinDMCall(_:)):
            return session.store.focusedChannelID.flatMap { session.store.channel($0)?.isPrivate } == true
        default:
            return true
        }
    }

    // MARK: - Banners & Status

    func showBanner(_ text: String?, tone: BannerView.Tone = .info, action: String? = nil, handler: (() -> Void)? = nil) {
        bannerContent = text.map { BannerContent(text: $0, tone: tone, action: action, handler: handler) }
        if offlineRetry == nil { showBannerContent() }
    }

    func setOffline(_ retry: (() -> Void)?) {
        if offlineRetry == nil, retry != nil { voice.leave() }
        offlineRetry = retry
        guard let retry else {
            showBannerContent()
            return
        }
        setStatus("Offline")
        banner.show("Can't reach Discord. Duhcord will reconnect automatically.", tone: .warning, action: "Try Now")
        banner.onAction = retry
        bannerAccessory.isHidden = false
    }

    private func showBannerContent() {
        guard let content = bannerContent else {
            banner.onAction = nil
            bannerAccessory.isHidden = true
            return
        }
        banner.show(content.text, tone: content.tone, action: content.action)
        banner.onAction = content.handler
        bannerAccessory.isHidden = false
    }

    func setUpdateAvailable(_ handler: (() -> Void)?) {
        updateHandler = handler
        guard let toolbar = window?.toolbar else { return }
        let index = toolbar.items.firstIndex { $0.itemIdentifier == .update }
        if handler != nil, index == nil {
            toolbar.insertItem(withItemIdentifier: .update, at: toolbar.items.count)
        } else if handler == nil, let index {
            toolbar.removeItem(at: index)
        }
    }

    @objc private func updateClicked(_ sender: Any?) { updateHandler?() }

    private func openDM(with userID: Snowflake) {
        session.directMessageChannel(with: userID) { [weak self] channelID in
            guard let self, let channelID else { return }
            self.select(place: .directMessages)
            self.select(channelID: channelID)
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func showVoiceProblem(title: String, detail: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    func setStatus(_ text: String?) {
        status = text
        updateTitle()
    }

    private func updateTitle() {
        guard let window else { return }
        let channel = session.store.focusedChannelID.flatMap { session.store.channel($0) }
        window.title = channel?.displayName ?? "Duhcord"
        let topic = channel?.topic?.split(separator: "\n").first.map(String.init) ?? ""
        let location = channel.map { $0.isPrivate ? "Direct Message" : ($0.guildId.flatMap { session.store.guilds[$0]?.name } ?? "") } ?? ""
        window.subtitle = status ?? (topic.isEmpty ? location : topic)
    }

    private var indicatorRefreshPending = false

    private func handle(_ change: Store.Change) {
        switch change {
        case .guilds:
            guildList.reload()
            channelList.reload()
            refreshAccount()
        case .channels(let guildID):
            messages.channelsChanged()
            forum.reload()
            if guildID == nil || place == .guild(guildID!) {
                channelList.reload()
                updateTitle()
            }
            refreshAccount()
        case .voice(let guildID):
            if place == .guild(guildID) { channelList.voiceMembersChanged() }
        case .streams(let guildID):
            if let guildID, place == .guild(guildID) { channelList.voiceMembersChanged() }
        case .presence(let userID):
            profiles.presenceChanged(userID)
            inspector.presenceDidUpdate(userID: userID)
            friendsWindow?.reload()
            if userID == session.store.me?.id {
                refreshAccount()
            } else {
                channelList.refreshPresence(userID)
            }
        case .memberList(let guildID):
            inspector.memberListDidUpdate(guildID: guildID)
        case .pins(let channelID):
            inspector.pinsDidUpdate(channelID: channelID)
        case .relationships:
            friendsWindow?.reload()
            guildList.reload()
            profiles.refreshSocial()
        case .note(let userID):
            profiles.refreshSocial(userID: userID)
        case .dmCall(let channelID):
            handleDMCallUpdate(channelID: channelID)
        case .messages(let channelID):
            privateChat.scan(channelID: channelID)
            privateV4.scan(channelID: channelID)
            messages.messagesChanged(in: channelID)
        case .unread:
            guard !indicatorRefreshPending else { return }
            indicatorRefreshPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                indicatorRefreshPending = false
                channelList.refreshIndicators()
                guildList.refreshIndicators()
                updateDockBadge()
            }
        }
    }

    private func handleDMCallUpdate(channelID: Snowflake) {
        let call = session.store.activeDMCalls[channelID]
        let myID = session.store.me?.id
        let isRingingMe = myID.map { call?.ringing?.contains($0) == true } ?? false
        if isRingingMe && voice.channelID != channelID {
            let name = session.store.channel(channelID)?.displayName ?? "Direct Message"
            ringingCallChannelID = channelID
            showBanner("Incoming call from \(name)…", tone: .info, action: "Join Call") { [weak self] in
                guard let self else { return }
                self.ringingCallChannelID = nil
                self.showBanner(nil)
                self.select(place: .directMessages)
                self.select(channelID: channelID)
                self.voice.joinDMCall(channelID: channelID, ring: false)
            }
        } else if ringingCallChannelID == channelID {
            ringingCallChannelID = nil
            showBanner(nil)
        }
        refreshCallToolbarItem()
    }

    @objc private func updateDockBadge() {
        let mentions = session.store.totalMentionCount
        NSApp.dockTile.badgeLabel = Settings.dockBadge && mentions > 0 ? String(mentions) : nil
    }

    // MARK: - Selection

    private func select(place: Place) {
        self.place = place
        guildList.select(place)
        channelList.show(place)
        if let remembered = lastChannel[place], session.store.channel(remembered) != nil {
            select(channelID: remembered)
        } else if let first = channelList.channelIDs.first {
            select(channelID: first)
        } else {
            session.store.focusedChannelID = nil
            centerContent.showMessages()
            messages.show(channelID: nil)
            inspector.setChannel(nil)
            refreshPrivateModeItem()
            refreshCallToolbarItem()
            updateTitle()
        }
    }

    private func select(channelID: Snowflake) {
        if !searchItem.searchField.stringValue.isEmpty {
            searchItem.searchField.stringValue = ""
            messages.filterText = ""
        }
        lastChannel[place] = channelID
        channelList.select(channelID)
        let ch = session.store.channel(channelID)
        if ch?.isForumOrMedia == true {
            messages.show(channelID: nil)
            centerContent.showForum(channelID: channelID)
        } else {
            let parentForum: Channel? = {
                guard let ch, ch.isThread, let pid = ch.parentId,
                      let parent = session.store.channel(pid), parent.isForumOrMedia else { return nil }
                return parent
            }()
            centerContent.showMessages(forumParent: parentForum)
            messages.show(channelID: channelID)
        }
        session.open(channelID: channelID)
        inspector.setChannel(channelID)
        privateChat.scan(channelID: channelID)
        privateV4.scan(channelID: channelID)
        refreshPrivateModeItem()
        refreshCallToolbarItem()
        updateTitle()
    }

    func jump(to channelID: Snowflake) {
        guard let channel = session.store.channel(channelID) else { return }
        let target: Place = channel.guildId.map { .guild($0) } ?? .directMessages
        lastChannel[target] = channelID
        select(place: target)
    }

    @objc func showQuickSwitcher(_ sender: Any?) {
        guard let window else { return }
        let switcher = QuickSwitcher(store: session.store) { [weak self] result in
            guard let self else { return }
            switch result {
            case .channel(let channelID):
                self.jump(to: channelID)
            case .voiceChannel(let channel):
                if let gid = channel.guildId { self.select(place: .guild(gid)) }
                self.voice.join(channel)
            case .guild(let guildID):
                self.select(place: .guild(guildID))
            case .user(let userID):
                self.openDM(with: userID)
            }
        }
        self.switcher = switcher
        switcher.present(over: window)
    }

    // MARK: - Private messaging

    private func refreshPrivateModeItem() {
        guard let item = privateModeItem else { return }
        let channelID = session.store.focusedChannelID
        let available = channelID.map {
            let status = privateChat.status(for: $0)
            return status != .unavailable && status != .locked
        } ?? false
        item.isEnabled = available
        item.subitems.forEach { $0.isEnabled = available }
        item.selectedIndex = channelID.map { privateChat.mode(for: $0) == .private ? 1 : 0 } ?? 0
        if !PrivateChatController.isSupported {
            item.toolTip = "Private messaging needs macOS 14 or later"
        } else if available {
            item.toolTip = "Standard messages, or end-to-end encrypted private messages that only Duhcord can read"
        } else {
            item.toolTip = "Private messaging is for one-to-one DMs"
        }
    }

    @objc private func privateModeChanged(_ sender: NSToolbarItemGroup) {
        setPrivateMode(sender.selectedIndex == 1)
    }

    @objc func togglePrivateMessages(_ sender: Any?) {
        guard let channelID = session.store.focusedChannelID else { return }
        setPrivateMode(privateChat.mode(for: channelID) != .private)
    }

    private func setPrivateMode(_ on: Bool) {
        guard let channelID = session.store.focusedChannelID,
              privateChat.status(for: channelID) != .unavailable,
              privateChat.status(for: channelID) != .locked else {
            refreshPrivateModeItem()
            return
        }
        if on, case .waiting = privateChat.status(for: channelID), !privateChat.hasRequest(in: channelID),
           let window, let name = privateChat.peer(in: channelID)?.displayName {
            let alert = NSAlert()
            alert.messageText = "Chat privately with \(name)?"
            alert.informativeText = "Duhcord sends \(name) a short message that sets up end-to-end encryption. If they use "
                + "Duhcord, their app answers it and private messaging starts. If not, they see a note asking them to."
            alert.addButton(withTitle: "Chat Privately")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                if response == .alertFirstButtonReturn { self.privateChat.setMode(.private, for: channelID) }
                self.refreshPrivateModeItem()
            }
            return
        }
        privateChat.setMode(on ? .private : .standard, for: channelID)
    }

    @objc func findInConversation(_ sender: Any?) {
        if !(window?.toolbar?.isVisible ?? true) { window?.toolbar?.isVisible = true }
        searchItem.beginSearchInteraction()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSSearchField) === searchItem.searchField else { return }
        messages.filterText = searchItem.searchField.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchItem.searchField, commandSelector == #selector(NSResponder.insertNewline(_:)) else {
            return false
        }
        let q = searchItem.searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }
        messages.filterText = ""
        openInspector(mode: .search)
        inspector.runServerSearch(query: q)
        return true
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        messages.filterText = ""
    }

    @objc func selectPreviousChannel(_ sender: Any?) { step(by: -1) }
    @objc func selectNextChannel(_ sender: Any?) { step(by: 1) }

    @objc func selectNextUnread(_ sender: Any?) {
        let store = session.store
        let candidates = store.privateChannels.map(\.id)
            + store.orderedGuilds.flatMap { guild in
                store.channelList(guildID: guild.id).compactMap { item -> Snowflake? in
                    if case .channel(let c) = item { return c.id }
                    return nil
                }
            }
        if let next = candidates.first(where: { store.isUnread($0) && $0 != store.focusedChannelID }) {
            jump(to: next)
        } else {
            NSSound.beep()
        }
    }

    private func step(by delta: Int) {
        let ids = channelList.channelIDs
        guard !ids.isEmpty else { return }
        let current = session.store.focusedChannelID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let next = max(0, min(ids.count - 1, current + delta))
        select(channelID: ids[next])
    }

    // MARK: - Toolbar

    private func refreshVoiceToolbar() {
        guard let toolbar = window?.toolbar else { return }
        let voiceIDs: [NSToolbarItem.Identifier] = [.voiceMute, .voiceDeafen, .voiceLeave]
        let present = toolbar.items.contains { $0.itemIdentifier == .voiceMute }
        if voice.isInCall, !present {
            let at = toolbar.items.firstIndex { $0.itemIdentifier == .jumpTo } ?? toolbar.items.count
            for (offset, id) in voiceIDs.enumerated() { toolbar.insertItem(withItemIdentifier: id, at: at + offset) }
        } else if !voice.isInCall, present {
            for index in toolbar.items.indices.reversed() where voiceIDs.contains(toolbar.items[index].itemIdentifier) {
                toolbar.removeItem(at: index)
            }
        }
        for item in toolbar.items { configureVoiceItem(item) }
        refreshCallToolbarItem()
    }

    private func configureVoiceItem(_ item: NSToolbarItem) {
        let micOff = voice.muted || voice.deafened || voice.serverMuted || voice.serverDeafened
        let soundOff = voice.deafened || voice.serverDeafened
        switch item.itemIdentifier {
        case .voiceMute:
            item.label = voice.muted ? "Unmute" : "Mute"
            item.image = NSImage(systemSymbolName: micOff ? "mic.slash.fill" : "mic.fill", accessibilityDescription: item.label)
        case .voiceDeafen:
            item.label = voice.deafened ? "Undeafen" : "Deafen"
            item.image = NSImage(systemSymbolName: soundOff ? "speaker.slash.fill" : "headphones", accessibilityDescription: item.label)
        case .voiceLeave:
            item.label = "Disconnect"
            item.image = NSImage(systemSymbolName: "phone.down.fill", accessibilityDescription: item.label)
        default:
            return
        }
        item.toolTip = item.label
    }

    private func showVoiceDetails() {
        guard voice.isInCall else { return }
        if voiceDetails == nil {
            let details = VoiceDetailsWindowController(voice: voice)
            details.onClose = { [weak self] in self?.voiceDetails = nil }
            voiceDetails = details
        }
        voiceDetails?.show()
    }

    @objc func toggleMute(_ sender: Any?) { voice.toggleMute() }
    @objc func toggleDeafen(_ sender: Any?) { voice.toggleDeafen() }
    @objc func leaveVoice(_ sender: Any?) { voice.leave() }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace,
            .privateMode, .call, .jumpTo, .search,
            .inbox, .threads, .pins, .privateSecurity, .members,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.voiceMute, .voiceDeafen, .voiceLeave, .update]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == .sidebarTrackingSeparator {
            return NSTrackingSeparatorToolbarItem(identifier: id, splitView: split.splitView, dividerIndex: 0)
        }
        if id == .privateMode {
            let group = NSToolbarItemGroup(itemIdentifier: .privateMode, titles: ["Standard", "Private"],
                                           selectionMode: .selectOne, labels: ["Standard", "Private"],
                                           target: self, action: #selector(privateModeChanged(_:)))
            group.label = "Messages"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            group.subitems.last?.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Private")
            privateModeItem = group
            refreshPrivateModeItem()
            return group
        }
        if id == .search {
            searchItem.searchField.placeholderString = "Search (Return for Server)"
            searchItem.searchField.delegate = self
            searchItem.searchField.sendsSearchStringImmediately = true
            searchItem.toolTip = "Type to filter this channel, press Return for full Server/DM search (⌘F)"
            searchItem.label = "Search"
            return searchItem
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        item.isBordered = true
        switch id {
        case .call:
            item.label = "Call"
            item.toolTip = "Start or Join DM Voice Call"
            item.image = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: "Call")
            item.action = #selector(startOrJoinDMCall(_:))
            item.autovalidates = false
            callToolbarItem = item
            refreshCallToolbarItem()
        case .inbox:
            item.label = "Inbox"
            item.toolTip = "Recent Mentions & Unreads (⇧⌘I)"
            let inboxBtn = NSButton(image: NSImage(systemSymbolName: "tray", accessibilityDescription: "Inbox") ?? NSImage(),
                                    target: self, action: #selector(showInbox(_:)))
            inboxBtn.bezelStyle = .texturedRounded
            item.view = inboxBtn
            inboxToolbarItem = item
        case .threads:
            item.label = "Threads"
            item.toolTip = "Active & Archived Threads (⇧⌘T)"
            item.image = NSImage(systemSymbolName: Theme.threadsSymbol, accessibilityDescription: "Threads")
            item.action = #selector(toggleThreadsInspector(_:))
        case .pins:
            item.label = "Pinned Messages"
            item.toolTip = "Pinned Messages (⇧⌘P)"
            item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: "Pinned Messages")
            item.action = #selector(togglePinsInspector(_:))
            pinsToolbarItem = item
        case .members:
            item.label = "Members"
            item.toolTip = "Toggle Members List (⌥⌘M)"
            item.image = NSImage(systemSymbolName: "person.2", accessibilityDescription: "Members List")
            item.action = #selector(toggleMembersInspector(_:))
            membersToolbarItem = item
        case .privateSecurity:
            item.label = "Private Security"
            item.toolTip = "Private Mode (MLS + Post-Quantum X-Wing), Roster & Governance"
            item.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "Private Security")
            item.action = #selector(showPrivateGovernance(_:))
            privateSecurityItem = item
        case .jumpTo:
            item.label = "Jump To"
            item.toolTip = "Jump to a channel or person (⌘K)"
            item.image = NSImage(systemSymbolName: "arrow.right.circle", accessibilityDescription: "Jump To")
            item.action = #selector(showQuickSwitcher(_:))
        case .update:
            item.label = "Update"
            item.toolTip = "A new version of Duhcord is available"
            item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Update")
            item.action = #selector(updateClicked(_:))
        case .voiceMute:
            item.action = #selector(toggleMute(_:))
            configureVoiceItem(item)
        case .voiceDeafen:
            item.action = #selector(toggleDeafen(_:))
            configureVoiceItem(item)
        case .voiceLeave:
            item.action = #selector(leaveVoice(_:))
            configureVoiceItem(item)
        default:
            return nil
        }
        return item
    }
}

extension NSToolbarItem.Identifier {
    static let jumpTo = Self("jumpTo")
    static let call = Self("call")
    static let inbox = Self("inbox")
    static let search = Self("search")
    static let threads = Self("threads")
    static let pins = Self("pins")
    static let members = Self("members")
    static let privateMode = Self("privateMode")
    static let privateSecurity = Self("privateSecurity")
    static let update = Self("update")
    static let voiceMute = Self("voiceMute")
    static let voiceDeafen = Self("voiceDeafen")
    static let voiceLeave = Self("voiceLeave")
}
