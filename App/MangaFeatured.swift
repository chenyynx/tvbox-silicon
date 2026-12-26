import SwiftUI
import TVCore

/// The comics at the top of a source's page: one across the whole top, or a fan of covers. Off shows neither.
enum MangaFeaturedStyle: String, CaseIterable, Identifiable {
    case hero, cards, off
    static let key = "manga.featuredStyle"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hero: L10n.text("Full-Width Cover")
        case .cards: L10n.text("Cover Flow")
        case .off: L10n.text("Off")
        }
    }
    var symbol: String {
        switch self {
        case .hero: "rectangle.portrait"
        case .cards: "square.stack"
        case .off: "eye.slash"
        }
    }
}

struct MangaFeaturedPicker: View {
    @StoredSetting private var style: MangaFeaturedStyle
    private let title: String
    init(key: String = MangaFeaturedStyle.key, standard: MangaFeaturedStyle = .hero, title: String = L10n.text("Featured Comics")) {
        _style = StoredSetting(wrappedValue: standard, key)
        self.title = title
    }
    var body: some View {
        Picker(title, selection: $style) {
            ForEach(MangaFeaturedStyle.allCases) { Label($0.title, menuIcon: $0.symbol).tag($0) }
        }
        .pickerStyle(.inline)
    }
}

/// The colour of the cover on show, which the page under it takes.
@MainActor @Observable final class MangaFeaturedTint { var tint: MangaTint? }

/// The page's canvas with a cover's colour washing down from its top.
struct MangaTintedBackdrop: View {
    let tint: MangaTint?
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Backdrop()
            if let tint {
                let color = tint.page(scheme)
                LinearGradient(stops: [.init(color: color, location: 0), .init(color: color.opacity(0.85), location: 0.45), .init(color: color.opacity(0), location: 0.95)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
        }
        .animation(.easeInOut(duration: 0.5), value: tint)
        .accessibilityHidden(true)
    }
}

struct MangaFeatured: View {
    let comics: [ShelfVolume]
    let style: MangaFeaturedStyle
    /// The page's width, and how far its bars reach over its top: the hero runs up under them.
    let width: CGFloat
    let above: CGFloat
    let page: MangaFeaturedTint
    /// A book's page, and what it says about itself: asked of its source only when the list told nothing.
    let destination: (ShelfVolume) -> AnyView
    let tell: (ShelfVolume) async -> Told?
    @State private var current: String?
    /// What a comic's own page says about it, asked for only once its cover has been on show for a moment.
    @State private var told: [String: Told] = [:]
    struct Told { var status: String?; var blurb: String }
    #if os(tvOS)
    @FocusState private var focused: String?
    #endif
    @Environment(\.colorScheme) private var scheme

    private var index: Int { comics.firstIndex { $0.id == current } ?? 0 }
    private var shown: ShelfVolume? { comics.indices.contains(index) ? comics[index] : nil }

    var body: some View {
        VStack(spacing: 14) {
            #if os(tvOS)
            flow
            #else
            if style == .hero, wide { stage } else if style == .hero { hero } else { flow }
            #endif
            #if !os(tvOS)
            if style != .hero || !wide { dots }
            #else
            dots
            #endif
        }
        .onAppear { if current == nil { current = comics.first?.id } }
        .onChange(of: comics.map(\.id)) { old, ids in
            // A fresh answer in another order: still on the first cover, it stays the first.
            if current == old.first { current = ids.first } else if current.map({ !ids.contains($0) }) ?? true { current = ids.first }
        }
        .task(id: shown?.id) { await settle() }
        #if DEBUG
        // `-qaMangaFeature <n>`: goes to the nth featured comic.
        .task {
            guard let at = UserDefaults.standard.string(forKey: "qaMangaFeature").flatMap({ Int($0) }) else { return }
            try? await Task.sleep(for: .seconds(4))
            if comics.indices.contains(at) { withAnimation(ContinuousMotion.settle) { current = comics[at].id } }
        }
        #endif
    }

    /// The page takes the cover's colour at once, its words after the viewer has stayed with it: turning through covers
    /// asks a source for nothing.
    private func settle() async {
        guard let comic = shown else { return }
        if let tint = await MangaTints.tint(comic.cover), !Task.isCancelled { page.tint = tint }
        guard told[comic.id] == nil else { return }
        try? await Task.sleep(for: .seconds(1.2))
        guard !Task.isCancelled, let answer = await tell(comic), !Task.isCancelled else { return }
        let blurb = answer.blurb.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        withAnimation(.easeOut(duration: 0.3)) { told[comic.id] = Told(status: answer.status, blurb: ContentText.display(blurb)) }
    }

    /// This source tells nothing about its comics.
    private var blurbless: Bool { !told.isEmpty && told.values.allSatisfy(\.blurb.isEmpty) }

    /// Title, "status · author", and two lines of what it is about. As tall with or without them.
    private func words(_ comic: ShelfVolume, low: Bool = false) -> some View {
        let told = told[comic.id]
        let facts = [told?.status, comic.detail.isEmpty ? nil : comic.detail].compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: Self.wordGap) {
            Text(ContentText.display(comic.title)).font(Self.titleFont).lineLimit(2).minimumScaleFactor(0.8)
            Text(facts.isEmpty ? " " : facts).font(Self.factFont).foregroundStyle(.secondary).lineLimit(1)
            if let blurb = told?.blurb, !blurb.isEmpty { Text(blurb).font(Self.blurbFont).foregroundStyle(.secondary).lineLimit(2) }
        }
        .multilineTextAlignment(.center)
        // As tall for every comic, so turning through them moves nothing under it.
        .frame(height: Self.wordRoom - (blurbless ? Self.blurbRoom : 0), alignment: low ? .bottom : .top)
    }
    #if os(tvOS)
    private static let titleFont = Font.system(size: 40, weight: .bold), factFont = Font.system(size: 25, weight: .medium), blurbFont = Font.system(size: 25), wordGap: CGFloat = 8, wordRoom: CGFloat = 210, blurbRoom: CGFloat = 62
    #else
    private static let titleFont = Font.title2.weight(.bold), factFont = Font.footnote.weight(.medium), blurbFont = Font.footnote, wordGap: CGFloat = 5, wordRoom: CGFloat = 122, blurbRoom: CGFloat = 34
    #endif

    private var dots: some View {
        HStack(spacing: 7) {
            ForEach(comics.indices, id: \.self) { at in
                Capsule().fill(.primary.opacity(at == index ? 0.75 : 0.2)).frame(width: at == index ? 16 : 6, height: 6)
            }
        }
        .animation(ContinuousMotion.highlight, value: index)
        .accessibilityHidden(true)
    }

    // MARK: Full width

    #if !os(tvOS)
    private var wide: Bool { width >= 640 }
    private var heroHeight: CGFloat { (width * 1.3).rounded() }

    private var hero: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(Array(comics.enumerated()), id: \.element.id) { at, comic in
                    RouteLink { destination(comic) } label: { slide(comic, near: abs(at - index) <= 1) }
                        .buttonStyle(.plain)
                        .frame(width: width)
                        .id(comic.id)
                        .accessibilityIdentifier("manga.featured")
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.never)
        .frame(height: heroHeight + 74)
        .padding(.top, -above)
        #if os(macOS)
        .overlay { arrows }
        #endif
    }

    private func slide(_ comic: ShelfVolume, near: Bool) -> some View {
        MangaFeatureCover(comic: comic, near: near)
            .frame(width: width, height: heroHeight)
            .overlay(alignment: .top) {
                // The clock and the bar's buttons stay readable over a light cover.
                LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom).frame(height: above + 24)
            }
            .mask { LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.6), .init(color: .clear, location: 0.93)], startPoint: .top, endPoint: .bottom) }
            .frame(maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottom) { words(comic, low: true).padding(.horizontal, 28) }
            .contentShape(Rectangle())
    }

    // MARK: A wide page's stage

    /// A portrait cover can't fill a wide page. Its words stand at the page's own leading edge, large, and the covers
    /// beside them in a row that runs back to the far edge, the one on show in front: nothing between them is empty.
    private var stage: some View {
        let card = min(236, max(168, (width * 0.17).rounded())), high = card * 1.5
        let gap: CGFloat = 40, text = min(580, (width * 0.4).rounded())
        return HStack(spacing: gap) {
            VStack(alignment: .leading, spacing: 26) {
                if let shown {
                    stageWords(shown).id(shown.id).transition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: shown.id)
                    HStack(spacing: 16) {
                        RouteLink { destination(shown) } label: {
                            let tint = page.tint ?? .plain
                            Text(L10n.text("Details")).font(.headline).foregroundStyle(tint.onButton(scheme))
                                .padding(.horizontal, 26).frame(height: 40)
                                .background(Capsule().fill(tint.button(scheme))).contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("manga.featured.open")
                        #if os(macOS)
                        // A mouse has no swipe.
                        HStack(spacing: 10) {
                            arrow("chevron.left", L10n.text("Previous"), to: index - 1, dims: true)
                            dots
                            arrow("chevron.right", L10n.text("Next"), to: index + 1, dims: true)
                        }
                        #else
                        dots
                        #endif
                    }
                }
            }
            .frame(width: text, height: high, alignment: .leading)
            row(card: card, across: width - text - gap - DiscoverLayout.gutter * 2)
        }
        .padding(.horizontal, DiscoverLayout.gutter)
        .padding(.top, above + 22).padding(.bottom, 34)
        .background {
            // The cover's colours over the page's top and out before its end.
            ZStack { if let shown { MangaFeatureCover(comic: shown, near: true, soft: true).id(shown.id).transition(.opacity) } }
                .animation(.easeInOut(duration: 0.5), value: shown?.id)
                .mask { LinearGradient(stops: [.init(color: .black.opacity(0.75), location: 0), .init(color: .black.opacity(0.5), location: 0.5), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom) }
        }
        .padding(.top, -above)
    }

    /// As tall for every book, so turning through them moves nothing.
    private func stageWords(_ comic: ShelfVolume) -> some View {
        let told = told[comic.id]
        let facts = [told?.status, comic.detail.isEmpty ? nil : comic.detail].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 10) {
            Text(ContentText.display(comic.title)).font(BookPage.title).lineLimit(2).minimumScaleFactor(0.8)
            Text(facts.isEmpty ? " " : facts).font(BookPage.facts.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
            if !blurbless {
                Text(told?.blurb ?? " ").font(BookPage.facts).lineSpacing(5).foregroundStyle(.primary.opacity(0.8)).lineLimit(3, reservesSpace: true).padding(.top, 4)
            }
        }
        .multilineTextAlignment(.leading)
    }

    /// The covers from the one on show back to the last that fits, each a little smaller and turned behind the one before.
    private func row(card own: CGFloat, across: CGFloat) -> some View {
        let flat = ContinuousMotion.reduced
        let fits = max(1, floor((across - own) / (own * 0.52)))
        // Spread so that the last one ends at the page's edge.
        let step = min(0.8, max(0.3, (across - own * 0.9) / (own * fits)))
        return ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(Array(comics.enumerated()), id: \.element.id) { at, comic in
                    let face = MangaFeatureCover(comic: comic, near: abs(at - index) <= 2)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                        .contentShape(Rectangle())
                    Group {
                        if at == index { RouteLink { destination(comic) } label: { face } }
                        else { Button { withAnimation(ContinuousMotion.settle) { current = comic.id } } label: { face } }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(comic.title)
                    .accessibilityIdentifier("manga.featured")
                    .frame(width: own, height: own * 1.5)
                    .visualEffect { content, proxy in
                        let away = proxy.frame(in: .scrollView(axis: .horizontal)).minX / own
                        let back = max(0, away)
                        return content
                            .scaleEffect(1 - min(back, 6) * 0.055)
                            .rotation3DEffect(.degrees(flat ? 0 : -min(back, 1) * 12), axis: (0, 1, 0), perspective: 0.5)
                            // One that leaves fades where it stands; the ones behind it come forward.
                            .offset(x: away < 0 ? -away * own : -back * own * (1 - step))
                            .opacity(away < 0 ? max(0, 1 + away * 1.8) : max(0, min(1, fits + 1 - away)))
                    }
                    .zIndex(-Double(at))
                    .id(comic.id)
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.trailing, max(0, across - own), for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $current, anchor: .leading)
        .scrollIndicators(.never)
        .scrollClipDisabled()
        .frame(width: across, height: own * 1.5)
    }
    #endif

    #if os(macOS)
    /// A mouse has no swipe.
    private var arrows: some View {
        HStack {
            arrow("chevron.left", L10n.text("Previous"), to: index - 1)
            Spacer()
            arrow("chevron.right", L10n.text("Next"), to: index + 1)
        }
        .padding(.horizontal, 10)
    }
    private func arrow(_ symbol: String, _ name: String, to at: Int, dims: Bool = false) -> some View {
        Button { withAnimation(ContinuousMotion.settle) { current = comics[at].id } } label: {
            Image(systemName: symbol).font(.headline).frame(width: 34, height: 34).glassSurface(.regular.interactive(), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(name)
        .opacity(comics.indices.contains(at) ? 1 : dims ? 0.35 : 0).disabled(!comics.indices.contains(at))
    }
    #endif

    // MARK: Cover flow

    #if os(tvOS)
    private var cardWidth: CGFloat { 280 }
    #else
    private var cardWidth: CGFloat { width >= 640 ? 220 : min(230, (width * 0.5).rounded()) }
    #endif

    /// The cover in the middle stands in front; its neighbours tuck in behind it, smaller and turned a little.
    private var flow: some View {
        VStack(spacing: 16) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(comics.enumerated()), id: \.element.id) { at, comic in
                        card(comic, at: at)
                            .frame(width: cardWidth, height: cardWidth * 1.5)
                            .zIndex(-Double(abs(at - index)))
                            .id(comic.id)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, max(0, (width - cardWidth) / 2), for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $current, anchor: .center)
            .scrollIndicators(.never)
            .scrollClipDisabled()
            .frame(height: cardWidth * 1.5)
            #if os(macOS)
            .overlay { arrows }
            #endif
            if let shown {
                words(shown).padding(.horizontal, 28).frame(maxWidth: 640)
                    .id(shown.id).transition(.opacity)
            }
        }
        #if os(tvOS)
        .padding(.top, 34)
        #else
        .padding(.top, 10)
        #endif
        .animation(.easeInOut(duration: 0.25), value: shown?.id)
        #if os(tvOS)
        .onChange(of: focused) { _, id in if let id { withAnimation(ContinuousMotion.settle) { current = id } } }
        .focusSection()
        #endif
    }

    @ViewBuilder private func card(_ comic: ShelfVolume, at: Int) -> some View {
        #if os(tvOS)
        RouteLink { destination(comic) } label: {
            Color.clear.aspectRatio(2.0 / 3.0, contentMode: .fit).overlay { ShelfCover(cover: comic.cover) }
        }
        .cardButton()
        .focused($focused, equals: comic.id)
        .scaleEffect(at == index ? 1 : 0.84)
        .animation(ContinuousMotion.settle, value: index)
        #else
        // The scroll view measures from inside its margins, so a card in the middle starts at zero there.
        // A cover at the side comes to the middle; the one in the middle opens.
        let face = MangaFeatureCover(comic: comic, near: abs(at - index) <= 1)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 14, y: 8)
            .contentShape(Rectangle())
        let own = cardWidth, flat = ContinuousMotion.reduced
        Group {
            if at == index {
                RouteLink { destination(comic) } label: { face }
            } else {
                Button { withAnimation(ContinuousMotion.settle) { current = comic.id } } label: { face }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(comic.title)
        .accessibilityIdentifier("manga.featured")
        .visualEffect { content, proxy in
            let away = (proxy.frame(in: .scrollView(axis: .horizontal)).midX - own / 2) / own
            let near = max(-2.5, min(2.5, away))
            return content
                .scaleEffect(1 - min(abs(near), 2) * 0.13)
                .rotation3DEffect(.degrees(flat ? 0 : -near * 14), axis: (0, 1, 0), perspective: 0.5)
                .offset(x: -near * own * 0.42)
                .opacity(abs(away) > 2.4 ? 0 : 1)
        }
        #endif
    }
}

#if !os(tvOS)
/// A featured cover: the list's thumbnail at once, then the picture as sharp as it is large while it is on show or next to it.
private struct MangaFeatureCover: View {
    let comic: ShelfVolume
    let near: Bool
    /// Only its colours, stretched.
    var soft = false
    @State private var sharp: CGImage?
    @State private var glow: CGImage?
    var body: some View {
        Color.clear.overlay {
            if soft {
                if let glow { Image(decorative: glow, scale: 1).resizable().interpolation(.high).scaledToFill() }
            } else {
                ZStack {
                    ShelfCover(cover: comic.cover)
                    if let sharp { Image(decorative: sharp, scale: 1).resizable().scaledToFill().transition(.opacity) }
                }
            }
        }
        .clipped()
        .task(id: near) {
            if soft {
                if glow == nil, let image = await comic.cover.image() { glow = MangaDetailBackdrop.glow(image) }
                return
            }
            guard near else { sharp = nil; return }
            guard sharp == nil, let image = await comic.cover.sharp(width: 1200), !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { sharp = image }
        }
    }
}
#endif
