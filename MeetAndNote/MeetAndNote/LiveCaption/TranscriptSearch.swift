import SwiftUI

// MARK: - State

/// State + matching logic for the transcript keyword search (⌘F) in the
/// main chat.
///
/// The object owns presentation (`isPresented`), the raw query text, the
/// list of matching caption IDs (feed order) and a cursor over them. The
/// view layer (`UnifiedChat`) feeds it the ordered captions via
/// `refresh(captions:)` whenever the query or the transcript changes, so
/// matches stay live while new captions keep streaming in.
@MainActor @Observable
final class TranscriptSearchState {

    // MARK: - Input

    /// Whether the search bar is visible. Toggled by the magnifier
    /// button in the top bar (⌘F); Esc or the × button dismisses.
    var isPresented = false

    /// Raw query as typed.
    var query = ""

    // MARK: - Derived

    /// IDs of captions whose `text` or `translation` contains the query,
    /// in feed order. Empty while the query is blank.
    private(set) var matchIDs: [UUID] = []
    private(set) var matchIDSet: Set<UUID> = []

    /// Index into `matchIDs` of the match the user is currently on.
    private(set) var cursor = 0

    /// Bumps on every navigation / match-reset so the feed can scroll
    /// even when `currentMatchID` didn't change (e.g. a new query whose
    /// first match happens to be the same caption).
    private(set) var navigationTick = 0

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Search bar is visible AND holds a usable query.
    var isEngaged: Bool {
        isPresented && !trimmedQuery.isEmpty
    }

    /// The caption the feed should scroll to and highlight strongly.
    var currentMatchID: UUID? {
        matchIDs.indices.contains(cursor) ? matchIDs[cursor] : nil
    }

    /// "2/17"-style counter for the search bar.
    var matchCountLabel: String {
        guard isEngaged else { return "" }
        return matchIDs.isEmpty ? "0" : "\(cursor + 1)/\(matchIDs.count)"
    }

    // MARK: - Presentation

    func present() {
        isPresented = true
    }

    func dismiss() {
        isPresented = false
        query = ""
        matchIDs = []
        matchIDSet = []
        cursor = 0
    }

    // MARK: - Matching

    /// Recomputes matches from the feed-ordered captions. Called when
    /// the query changes and as captions arrive/mutate, so a running
    /// stream keeps producing matches.
    ///
    /// Cursor policy: stay on the same caption when it still matches;
    /// otherwise snap to (and scroll to) the first match.
    func refresh(captions: [Caption]) {
        let needle = trimmedQuery
        guard isPresented, !needle.isEmpty else {
            matchIDs = []
            matchIDSet = []
            cursor = 0
            return
        }

        let previous = currentMatchID
        matchIDs = captions
            .filter { Self.matches(caption: $0, needle: needle) }
            .map(\.id)
        matchIDSet = Set(matchIDs)

        if let previous, let index = matchIDs.firstIndex(of: previous) {
            cursor = index
        } else {
            cursor = 0
            navigationTick += 1   // ensure the feed scrolls to match #1
        }
    }

    /// Case- and diacritic-insensitive containment over the caption text
    /// and its translation (if any) — the same two surfaces the user
    /// sees in the feed.
    nonisolated static func matches(caption: Caption, needle: String) -> Bool {
        guard !needle.isEmpty else { return false }
        return contains(caption.text, needle: needle)
            || (caption.translation.map { contains($0, needle: needle) } ?? false)
    }

    nonisolated private static func contains(_ haystack: String, needle: String) -> Bool {
        haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    // MARK: - Navigation

    func nextMatch() {
        guard !matchIDs.isEmpty else { return }
        cursor = (cursor + 1) % matchIDs.count
        navigationTick += 1
    }

    func previousMatch() {
        guard !matchIDs.isEmpty else { return }
        cursor = (cursor - 1 + matchIDs.count) % matchIDs.count
        navigationTick += 1
    }

    // MARK: - Highlighting

    /// `text` with every case-/diacritic-insensitive occurrence of
    /// `needle` highlighted, for rendering inside a chat bubble.
    /// `strong` (the current match) paints solid find-bar yellow with
    /// black text; other bubbles get a softer wash so context still
    /// reads.
    nonisolated static func highlighted(
        _ text: String,
        needle: String,
        strong: Bool
    ) -> AttributedString {
        guard !needle.isEmpty,
              let first = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
        else {
            return AttributedString(text)
        }

        var result = AttributedString()
        var cursor = text.startIndex
        var hit: Range<String.Index>? = first

        while let range = hit {
            if cursor < range.lowerBound {
                result.append(AttributedString(String(text[cursor..<range.lowerBound])))
            }
            var match = AttributedString(String(text[range]))
            if strong {
                match.backgroundColor = .yellow
                match.foregroundColor = .black
            } else {
                match.backgroundColor = .yellow.opacity(0.40)
            }
            result.append(match)
            cursor = range.upperBound
            hit = cursor < text.endIndex
                ? text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<text.endIndex)
                : nil
        }
        if cursor < text.endIndex {
            result.append(AttributedString(String(text[cursor..<text.endIndex])))
        }
        return result
    }
}

// MARK: - Find bar

/// Compact find bar shown under the top bar while transcript search is
/// active: query field, live match counter, prev/next steppers, close.
///
/// Keyboard: ↩ / ⌘G next match · ⇧↩ / ⇧⌘G previous · esc closes.
struct TranscriptSearchBar: View {
    @Bindable var search: TranscriptSearchState

    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField("Search transcript", text: $search.query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        search.previousMatch()
                    } else {
                        search.nextMatch()
                    }
                    return .handled
                }
                .onKeyPress(.escape) {
                    search.dismiss()
                    return .handled
                }

            if search.isEngaged {
                Text(search.matchCountLabel)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .foregroundStyle(search.matchIDs.isEmpty ? Color.orange : .secondary)
                    .frame(minWidth: 34, alignment: .trailing)
                    .contentTransition(.numericText())
            }

            Divider()
                .frame(height: 14)

            Button {
                search.previousMatch()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(search.matchIDs.isEmpty)
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .help("Previous match (⇧↩)")

            Button {
                search.nextMatch()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(search.matchIDs.isEmpty)
            .keyboardShortcut("g", modifiers: .command)
            .help("Next match (↩)")

            Button {
                search.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help("Close search (esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 360, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.8)
        )
        .onAppear { fieldFocused = true }
    }
}
