import AppKit
import DuhcordCore
import DuhcordCryptoKit

/// Native macOS Private Security & Cryptographic Roster Popover (Tiers 1–4).
/// Displays MLS + Hybrid PQ (`ML-KEM-768 + X25519`) status, 60-digit Safety Number,
/// verified member & device roster, pending join requests, Admin governance controls,
/// carrier selector (DenseText vs. ASCII-85 AutoMod-safe), and active Reel v2 upload controls.
@MainActor
final class PrivateGovernanceViewController: NSViewController {
    private let channelID: Snowflake
    private let store: Store
    private let controller: PrivateV4Controller
    private let uploadManager: UploadManager
    private let stack = NSStackView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")

    init(channelID: Snowflake, store: Store, controller: PrivateV4Controller, uploadManager: UploadManager) {
        self.channelID = channelID
        self.store = store
        self.controller = controller
        self.uploadManager = uploadManager
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let scroll = VerticalScrollView(frame: NSRect(x: 0, y: 0, width: 280, height: 480))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 16, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = GovernanceFlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        view = scroll
        rebuild()
    }

    func rebuild() {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let channel = store.channel(channelID)
        let summary = controller.summary(for: channelID)

        let title = NSTextField(labelWithString: "Private Security (MLS + PQ X-Wing)")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        stack.addArrangedSubview(title)

        let sub = NSTextField(wrappingLabelWithString:
            "Hybrid ML-KEM-768 + X25519 · Strict Forward Secrecy · Zero-Network Sandbox Vault")
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        stack.addArrangedSubview(sub)

        if controller.vaultLocked {
            addBanner("Vault Locked (Fail-Closed): \(controller.lockError ?? "Keychain unavailable")", color: .systemRed)
            return
        }

        if let alert = controller.channelAlerts[channelID] {
            addBanner(alert, color: .systemOrange)
        }

        if let slow = channel?.rateLimitPerUser, slow > 0 {
            addBanner("Slowmode active: 1 message every \(slow)s (respected automatically).", color: .secondaryLabelColor)
        }

        // Active Reel v2 Uploads for this channel
        let channelJobs = uploadManager.jobs.values.filter { $0.channelID == channelID }
        for job in channelJobs {
            addUploadJobRow(job)
        }

        // Setup / Bootstrap actions when not yet active
        if summary == nil || summary?.active == false {
            addSetupSection(channel: channel, summary: summary)
        } else if let summary {
            addActiveGroupSection(channel: channel, summary: summary)
        }

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = statusLabel.stringValue.hasPrefix("Error:") ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = statusLabel.stringValue.isEmpty
        stack.addArrangedSubview(statusLabel)
    }

    private func addSetupSection(channel: Channel?, summary: CryptoGroupSummary?) {
        let isRestricted = store.isRoleRestrictedChannel(channelID)
        if summary?.requiresPrivateSend == true && isRestricted {
            addBanner(
                "Role-restricted channel in a Tier 4 Private Server — isolated Tier 3 group required (Guild Root keys are never shared here).",
                color: .systemOrange
            )
        }

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8

        let joinBtn = makeButton("Post KeyPackage (Join)") { [weak self] in
            self?.runAction("Posting signed PQ KeyPackage…") {
                try await self?.controller.postKeyPackage(in: self?.channelID ?? "")
            }
        }
        row.addArrangedSubview(joinBtn)

        let pinsBtn = makeButton("Check Pinned Anchor") { [weak self] in
            guard let self else { return }
            self.controller.bootstrapFromPins(in: self.channelID)
            self.setStatus("Checking pinned ChannelCheckpoint…")
        }
        row.addArrangedSubview(pinsBtn)
        stack.addArrangedSubview(row)

        if let ch = channel {
            if ch.kind == .groupDM {
                let enableGDM = makeButton("Enable Private Group DM (Tier 2)") { [weak self] in
                    self?.runAction("Creating Tier 2 Group DM MLS group…") {
                        try await self?.controller.enableManagedPrivate(in: ch.id)
                    }
                }
                stack.addArrangedSubview(enableGDM)
            } else if let gid = ch.guildId {
                if store.isAdministrator(in: gid) {
                    let enableCh = makeButton("Enable Private Channel (Tier 3 · Admin)") { [weak self] in
                        self?.runAction("Creating Tier 3 Private Channel & pinning anchor…") {
                            try await self?.controller.enableManagedPrivate(in: ch.id)
                        }
                    }
                    stack.addArrangedSubview(enableCh)
                }
                if store.isServerOwner(in: gid) {
                    let enableServer = makeButton("Enable Private Server by Default (Tier 4 · Owner)") { [weak self] in
                        self?.runAction("Creating Tier 4 Guild Root & pinning GuildAnchor…") {
                            try await self?.controller.enablePrivateServer(guildID: gid, anchorChannelID: ch.id)
                        }
                    }
                    stack.addArrangedSubview(enableServer)
                }
            }
        }
    }

    private func addActiveGroupSection(channel: Channel?, summary: CryptoGroupSummary) {
        let tierText = summary.tier ?? "Private"
        let info = NSTextField(labelWithString:
            "Tier: \(tierText) · Epoch \(summary.epoch) · Members: \(summary.members.count) · HEVC: \(summary.allSupportHEVC ? "Yes" : "H.264")")
        info.font = .systemFont(ofSize: 12, weight: .medium)
        stack.addArrangedSubview(info)

        if let sn = summary.safetyNumber {
            let snBox = NSTextField(wrappingLabelWithString: "Safety Number:\n\(sn)")
            snBox.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            snBox.isSelectable = true
            stack.addArrangedSubview(snBox)

            let copyBtn = makeButton("Copy Safety Number") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sn, forType: .string)
            }
            stack.addArrangedSubview(copyBtn)
        }

        // Carrier & PCS controls
        let ctrlRow = NSStackView()
        ctrlRow.orientation = .horizontal
        ctrlRow.spacing = 8

        let pcsBtn = makeButton("Rotate My Keys (PCS)") { [weak self] in
            guard let self else { return }
            self.runAction("Rotating leaf keys (TreeKEM Update)…") {
                try await self.controller.rotateMyKeys(in: self.channelID)
            }
        }
        ctrlRow.addArrangedSubview(pcsBtn)

        if summary.isLocalAdmin, let policy = summary.policy {
            let nextCarrier: CryptoCarrierMode = policy.carrierMode == .denseText ? .ascii85 : .denseText
            let nextLabel = nextCarrier == .ascii85 ? "Switch to ASCII-85 (AutoMod-safe)" : "Switch to DenseText"
            let carrierBtn = makeButton(nextLabel) { [weak self] in
                guard let self else { return }
                self.runAction("Updating channel carrier policy…") {
                    try await self.controller.updatePolicy(in: self.channelID, carrier: nextCarrier)
                }
            }
            ctrlRow.addArrangedSubview(carrierBtn)
        }
        stack.addArrangedSubview(ctrlRow)

        // Pending Join Requests (KeyPackages)
        if !summary.pendingRequests.isEmpty {
            let header = NSTextField(labelWithString: "Pending Join Requests (\(summary.pendingRequests.count))")
            header.font = .systemFont(ofSize: 12, weight: .semibold)
            stack.addArrangedSubview(header)

            if summary.isLocalAdmin && summary.pendingRequests.count > 1 {
                let admitAll = makeButton("Admit All (\(summary.pendingRequests.count)) in 1 Commit") { [weak self] in
                    guard let self else { return }
                    self.runAction("Admitting all pending devices…") {
                        try await self.controller.admitMembers(in: self.channelID, pending: summary.pendingRequests)
                    }
                }
                stack.addArrangedSubview(admitAll)
            }

            for req in summary.pendingRequests {
                let row = NSStackView()
                row.orientation = .horizontal
                row.spacing = 6
                let name = store.user(String(req.userID))?.displayName ?? "User \(req.userID)"
                let lbl = NSTextField(labelWithString: "\(name) (\(req.client)) · \(req.keyCode.prefix(11))…")
                lbl.font = .systemFont(ofSize: 11)
                row.addArrangedSubview(lbl)

                if summary.isLocalAdmin || channel?.kind == .dm {
                    let btnTitle = channel?.kind == .dm ? "Accept DM" : "Admit"
                    let btn = makeButton(btnTitle) { [weak self] in
                        guard let self else { return }
                        self.runAction("Admitting \(name)…") {
                            if channel?.kind == .dm {
                                try await self.controller.acceptDMRequest(in: self.channelID, pending: req)
                            } else {
                                try await self.controller.admitMembers(in: self.channelID, pending: [req])
                            }
                        }
                    }
                    row.addArrangedSubview(btn)
                }
                stack.addArrangedSubview(row)
            }
        }

        // Active Cryptographic Roster
        let rosterHeader = NSTextField(labelWithString: "Cryptographic Roster (\(summary.members.count) devices)")
        rosterHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        stack.addArrangedSubview(rosterHeader)

        let meUID = store.me?.id.snowflakeValue
        for member in summary.members {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 6
            let name = store.user(String(member.userID))?.displayName ?? "User \(member.userID)"
            let badge = member.isAdmin ? " [Admin]" : ""
            let lbl = NSTextField(labelWithString: "\(name)\(badge) · \(member.client)")
            lbl.font = .systemFont(ofSize: 11)
            row.addArrangedSubview(lbl)

            if summary.isLocalAdmin && member.userID != meUID {
                if !member.isAdmin {
                    let promote = makeButton("Promote") { [weak self] in
                        guard let self else { return }
                        self.runAction("Promoting \(name) to cryptographic Admin…") {
                            try await self.controller.updatePolicy(in: self.channelID, promoteUserIDs: [member.userID])
                        }
                    }
                    row.addArrangedSubview(promote)
                } else if (summary.policy?.adminKeys.count ?? 0) > 1 {
                    let demote = makeButton("Demote") { [weak self] in
                        guard let self else { return }
                        self.runAction("Demoting \(name)…") {
                            try await self.controller.updatePolicy(in: self.channelID, demoteUserIDs: [member.userID])
                        }
                    }
                    row.addArrangedSubview(demote)
                }
                let kick = makeButton("Remove") { [weak self] in
                    guard let self else { return }
                    self.runAction("Removing \(name) & rotating epoch keys…") {
                        try await self.controller.removeMember(
                            in: self.channelID,
                            userID: member.userID,
                            deviceIDHex: member.deviceIDHex
                        )
                    }
                }
                row.addArrangedSubview(kick)
            }
            stack.addArrangedSubview(row)
        }
    }

    private func addUploadJobRow(_ job: UploadManager.ReelUploadJob) {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 4

        let desc: String
        switch job.phase {
        case .encoding(let p): desc = "Reel v2 Encoding: \(Int((p * 100).rounded()))%"
        case .awaitingConfirmation(let msgs, let secs):
            desc = "Video needs \(msgs) messages (~\(secs)s). Compress smaller to reduce Discord API traffic?"
        case .uploading(let b, let total, _): desc = "Uploading encrypted batch \(b)/\(total)…"
        case .paused(let done, let total, let reason): desc = "Paused (\(done)/\(total)): \(reason)"
        case .postingManifest: desc = "Posting signed Reel v2 manifest…"
        case .completed: desc = "Reel v2 upload completed."
        case .failed(let e): desc = "Upload failed: \(e)"
        case .cancelled: desc = "Upload cancelled."
        }

        let lbl = NSTextField(wrappingLabelWithString: desc)
        lbl.font = .systemFont(ofSize: 11, weight: .medium)
        box.addArrangedSubview(lbl)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 6
        switch job.phase {
        case .awaitingConfirmation:
            btnRow.addArrangedSubview(makeButton("Compress Smaller (1–3 msgs)") { [weak self] in
                self?.uploadManager.compressSmaller(job.id)
                self?.rebuild()
            })
            btnRow.addArrangedSubview(makeButton("Send Anyway") { [weak self] in
                self?.uploadManager.confirmSend(job.id)
                self?.rebuild()
            })
        case .uploading:
            btnRow.addArrangedSubview(makeButton("Pause") { [weak self] in
                self?.uploadManager.pause(job.id)
                self?.rebuild()
            })
        case .paused:
            btnRow.addArrangedSubview(makeButton("Resume") { [weak self] in
                self?.uploadManager.resumeUpload(job.id)
                self?.rebuild()
            })
        default:
            break
        }
        btnRow.addArrangedSubview(makeButton("Cancel & Delete Chunks") { [weak self] in
            self?.uploadManager.cancelAndDeleteUploaded(job.id)
            self?.rebuild()
        })
        box.addArrangedSubview(btnRow)
        stack.addArrangedSubview(box)
    }

    private func addBanner(_ text: String, color: NSColor) {
        let lbl = NSTextField(wrappingLabelWithString: text)
        lbl.font = .systemFont(ofSize: 11, weight: .medium)
        lbl.textColor = color
        stack.addArrangedSubview(lbl)
    }

    private func makeButton(_ title: String, action: @escaping @MainActor () -> Void) -> NSButton {
        let btn = ActionButton(title: title, actionBlock: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        return btn
    }

    private func runAction(_ status: String, _ work: @escaping @MainActor () async throws -> Void) {
        setStatus(status)
        Task { @MainActor [weak self] in
            do {
                try await work()
                self?.setStatus("Done.")
                self?.rebuild()
            } catch {
                self?.setStatus("Error: \(error.localizedDescription)")
            }
        }
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.textColor = text.hasPrefix("Error:") ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = text.isEmpty
    }
}

@MainActor
private final class GovernanceFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class ActionButton: NSButton {
    private let actionBlock: @MainActor () -> Void

    init(title: String, actionBlock: @escaping @MainActor () -> Void) {
        self.actionBlock = actionBlock
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(pressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func pressed() {
        actionBlock()
    }
}
