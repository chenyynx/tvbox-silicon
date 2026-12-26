import SwiftUI
import TVCore

/// Tells Bangumi how far comics and novels were read, for someone signed in there. A book counts once it has been open a
/// minute; what couldn't be sent waits on the device. Never in Incognito, only from the main profile, and never an imported
/// file or a book from the reader's own server.
@MainActor final class BangumiSync {
    static let shared = BangumiSync()
    private static let key = "bangumi.pending"
    /// Pages turn every few seconds; one message a while is enough.
    static let pause: Duration = .seconds(8)

    private struct Waiting: Codable { var title: String; var author: String?; var isNovel: Bool; var place: Bangumi.Place }
    private var waiting: [String: Waiting]
    private var told: [String: String] = [:]
    private var opened: [String: Date] = [:]
    private var timer: Task<Void, Never>?
    private var sending = false

    init() {
        waiting = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Waiting].self, from: $0) } ?? [:]
    }

    static func covers(_ book: ReadingCommunity.Book) -> Bool {
        book.isPublic && !book.title.isEmpty && Incognito.remembers(book.isNovel ? .novels : .manga)
    }

    /// From the readers, whenever they save their place.
    func read(_ book: ReadingCommunity.Book, part: String, finished: Bool, place found: () -> Bangumi.Place) {
        guard Self.covers(book), Profiles.shared.current.isMain else { return }
        let key = book.key
        guard let since = opened[key] else { opened[key] = Date(); return }
        guard Date().timeIntervalSince(since) >= ReadingReporter.minimumTime else { return }
        // The same chapter, page after page.
        let point = part + (finished ? "|end" : "")
        guard told[key] != point else { return }
        told[key] = point
        let place = found()
        waiting[key] = Waiting(title: book.title, author: book.author, isNovel: book.isNovel, place: place)
        save()
        timer?.cancel()
        timer = Task { try? await Task.sleep(for: Self.pause); if !Task.isCancelled { flush() } }
    }

    func flush() {
        guard !sending, !waiting.isEmpty else { return }
        sending = true
        Task {
            defer { sending = false }
            guard await BangumiClient.shared.user != nil else { waiting = [:]; save(); return }
            for (key, item) in waiting {
                do {
                    let done = try await BangumiClient.shared.read(.init(title: item.title, author: item.author, isNovel: item.isNovel), place: item.place)
                    // Another page may have been turned meanwhile.
                    if done, waiting[key]?.place == item.place { waiting[key] = nil; save() }
                } catch {
                    Diagnostics.shared.record(.debug, "bangumi", "progress not sent: \(Diagnostics.describe(error))")
                    return
                }
            }
        }
    }

    private func save() {
        if waiting.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key) }
        else { UserDefaults.standard.set(try? JSONEncoder().encode(waiting), forKey: Self.key) }
    }
}

extension Bangumi.Status {
    var title: String {
        switch self {
        case .planned: L10n.text("Plan to Read")
        case .reading: L10n.text("Reading Now")
        case .finished: L10n.text("Finished Reading")
        case .onHold: L10n.text("On Hold")
        case .dropped: L10n.text("Dropped")
        }
    }
    var symbol: String {
        switch self {
        case .planned: "bookmark"
        case .reading: "book"
        case .finished: "checkmark.circle"
        case .onHold: "clock"
        case .dropped: "eye.slash"
        }
    }
    static let listed: [Self] = [.planned, .reading, .finished, .onHold, .dropped]
}

/// On a comic's or a novel's page: its score on Bangumi and, signed in, where the reader is with it there, to change with a
/// tap. Nothing shows for a book Bangumi doesn't have.
struct BangumiLine: View {
    let book: ReadingCommunity.Book
    @State private var subject: Bangumi.Subject?
    @State private var collection: Bangumi.Collection?
    @State private var signedIn = false
    @State private var failed = false
    #if os(tvOS)
    private static let size: CGFloat = 28
    #else
    private static let size: CGFloat = 16
    #endif

    var body: some View {
        // A stack, not a Group: with nothing in it yet, a Group would never start the task.
        ZStack(alignment: .leading) {
            if let subject, score(subject) != nil || signedIn {
                HStack(spacing: Self.size * 0.8) {
                    if let score = score(subject) {
                        HStack(spacing: Self.size * 0.4) {
                            RatingBadge(value: score, size: Self.size)
                            Text(L10n.text("%lld votes", subject.votes)).foregroundStyle(.secondary)
                        }
                        .environment(\.ratingLinkContext, RatingLinkContext(name: book.title, bangumiID: subject.id))
                    }
                    if signedIn { mine(subject) }
                }
                .lineLimit(1)
                #if os(tvOS)
                .font(.callout.weight(.medium))
                #else
                .font(.footnote)
                .frame(height: 26)
                #endif
                .transition(.opacity)
                .accessibilityIdentifier("book.bangumi")
            }
        }
        .task(id: book.key) { await load() }
    }

    private func score(_ subject: Bangumi.Subject) -> RatingValue? { RatingValue.bangumi(subject.score).flatMap { RatingSites.shown([$0]).first } }

    private var state: String {
        guard let collection else { return L10n.text("Add to Bangumi") }
        var parts = [collection.status.title]
        if collection.status != .finished {
            if collection.chapter > 0 { parts.append(L10n.text("Chapter %lld", collection.chapter)) }
            else if collection.volume > 0 { parts.append(L10n.text("Volume %lld", collection.volume)) }
        }
        if collection.rating > 0 { parts.append("★ \(collection.rating)") }
        return parts.joined(separator: " · ")
    }

    private func mine(_ subject: Bangumi.Subject) -> some View {
        Menu {
            Section(L10n.text("Bangumi")) {
                ForEach(Bangumi.Status.listed) { status in
                    Button { change(subject) { $0.status = status } send: { try await $0.set(subject.id, status: status) } } label: {
                        Label(status.title, menuIcon: collection?.status == status ? "checkmark" : status.symbol)
                    }
                }
            }
            Menu(L10n.text("My Rating"), menuIcon: "star") {
                ForEach((1...10).reversed(), id: \.self) { rating in
                    Button { change(subject) { $0.rating = rating } send: { try await $0.rate(subject.id, rating) } } label: {
                        if collection?.rating == rating { Label("\(rating)", menuIcon: "checkmark") } else { Text("\(rating)") }
                    }
                }
                if collection?.rating ?? 0 > 0 {
                    Button(L10n.text("Remove Rating"), menuIcon: "trash", role: .destructive) { change(subject) { $0.rating = 0 } send: { try await $0.rate(subject.id, 0) } }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(failed ? L10n.text("Not saved. Try again.") : state).contentTransition(.opacity)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            #if !os(tvOS)
            .fontWeight(.medium).padding(.horizontal, 11).frame(height: 26)
            .background(.primary.opacity(0.08), in: Capsule()).contentShape(Capsule())
            #endif
        }
        #if os(tvOS)
        .controlButton()
        #else
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        #endif
        .accessibilityIdentifier("book.bangumi.mine")
    }

    /// Shown at once; put back, and said so, when Bangumi didn't take it.
    private func change(_ subject: Bangumi.Subject, _ edit: (inout Bangumi.Collection) -> Void, send: @escaping (BangumiClient) async throws -> Void) {
        let old = collection
        var next = old ?? Bangumi.Collection(status: .reading)
        edit(&next)
        withAnimation(.smooth) { collection = next; failed = false }
        Task {
            do { try await send(.shared) } catch {
                Diagnostics.shared.record(.warning, "bangumi", "change not saved: \(Diagnostics.describe(error))")
                let still = await BangumiClient.shared.user != nil
                withAnimation(.smooth) { collection = old; failed = true; signedIn = still }
                try? await Task.sleep(for: .seconds(3))
                withAnimation(.smooth) { failed = false }
            }
        }
    }

    private func load() async {
        guard BangumiSync.covers(book) else { return }
        let isSignedIn = await BangumiClient.shared.user != nil
        guard isSignedIn || RatingSites.isOn(.bangumi) else { return }
        guard let found = try? await BangumiClient.shared.subject(book), !Task.isCancelled else { return }
        var own: Bangumi.Collection?, knows = false
        // Unknown isn't "not collected": without an answer nothing about the reader shows.
        if isSignedIn, let answer = try? await BangumiClient.shared.collection(found.id) { own = answer; knows = true }
        else if isSignedIn, await BangumiClient.shared.user != nil { knows = await isUncollected(found.id) }
        guard !Task.isCancelled else { return }
        withAnimation(.smooth) { subject = found; collection = own; signedIn = knows }
    }
    /// `try?` flattens "no answer" and "not in the collection" into one nil; this tells them apart.
    private func isUncollected(_ id: Int) async -> Bool {
        do { return try await BangumiClient.shared.collection(id) == nil } catch { return false }
    }
}

/// Settings › Bangumi: sign in with a token made on Bangumi's own page, see whose it is, sign out.
struct BangumiAccountView: View {
    @State private var user: BangumiUser?
    @State private var loaded = false
    @State private var token = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        SettingsPage(title: L10n.text("Bangumi"), symbol: "books.vertical", glassCards: true) {
            if let user {
                SettingsGroup(footer: L10n.text("Comics and novels you read are marked as being read on Bangumi, with the last chapter you finished. Progress there never goes backward. Imported books, your own servers and Incognito are left out.")) {
                    SettingsRow(symbol: "person.crop.circle.fill", tint: .pink, title: user.nickname, subtitle: L10n.text("Signed in to Bangumi")) {
                        Button(L10n.text("Sign Out")) {
                            withAnimation(.smooth) { self.user = nil }
                            Task { await BangumiClient.shared.signOut() }
                        }
                        .settingsButton().accessibilityIdentifier("bangumi.signOut")
                    }
                }
            } else if loaded {
                SettingsGroup(title: L10n.text("1. Get a Token"), footer: L10n.text("Sign in on Bangumi's page, create an access token and copy it. It works for up to a year.")) {
                    #if os(tvOS)
                    HStack(spacing: 40) {
                        if let image = QRCode.image(Bangumi.tokenPage.absoluteString) {
                            Image(image, scale: 1, label: Text(L10n.text("QR code of %@", page))).interpolation(.none).resizable().scaledToFit()
                                .padding(16).frame(width: 240, height: 240).background(.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        Text(page).font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                    #else
                    SettingsRow(symbol: "link", tint: .blue, title: L10n.text("Access Token"), subtitle: page) {
                        Link(L10n.text("Open"), destination: Bangumi.tokenPage).settingsButton()
                    }
                    #endif
                }
                SettingsGroup(title: L10n.text("2. Paste It Here"), footer: error ?? L10n.text("The token stays in this device's Keychain. Scores show without signing in.")) {
                    HStack(spacing: 12) {
                        SecureField(L10n.text("Access Token"), text: $token, prompt: Text(L10n.text("Access Token")))
                            .labelsHidden()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            #if os(macOS)
                            .textFieldStyle(.roundedBorder)
                            #endif
                            .onSubmit(signIn)
                            .accessibilityIdentifier("bangumi.token")
                        Button(action: signIn) {
                            Text(L10n.text("Sign In")).opacity(working ? 0 : 1).overlay { if working { ProgressView().controlSize(.small) } }
                        }
                        .settingsButton(prominent: true)
                        .disabled(working || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("bangumi.signIn")
                    }
                    #if !os(tvOS)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    #endif
                }
            }
        }
        .task { user = await BangumiClient.shared.user; loaded = true }
    }

    private var page: String { "next.bgm.tv/demo/access-token" }

    private func signIn() {
        guard !working, !token.isEmpty else { return }
        working = true; error = nil
        Task {
            do {
                let signed = try await BangumiClient.shared.signIn(token: token)
                token = ""
                withAnimation(.smooth) { user = signed }
            } catch { withAnimation(.smooth) { self.error = error.localizedDescription } }
            working = false
        }
    }
}
