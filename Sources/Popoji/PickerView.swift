import SwiftUI

struct PickerView: View {
    private static let fullyVisibleRows = 7
    private static let partialRowFraction: CGFloat = 0.5
    private static let rowHeight: CGFloat = 32
    private static let rowSpacing: CGFloat = 2

    let emojis: [Emoji]
    let selectedIndex: Int
    @ObservedObject var skinToneStore: SkinToneStore
    let onSelect: (Emoji) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if emojis.isEmpty {
                Text("No matching emoji")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 46)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: Self.rowSpacing) {
                            ForEach(Array(emojis.enumerated()), id: \.element.id) { index, emoji in
                                Button {
                                    onSelect(emoji)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(skinToneStore.selected.applying(to: emoji.symbol))
                                            .font(.system(size: 19))
                                            .frame(width: 26)
                                        Text(emoji.name)
                                            .font(.system(size: 13))
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                                    .background {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(index == selectedIndex ? Color.accentColor.opacity(0.16) : Color.clear)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .frame(height: listHeight)
                    .onAppear { scrollToSelection(using: proxy) }
                    .onChange(of: selectedIndex) { _ in scrollToSelection(using: proxy) }
                }
                .padding(.vertical, 8)
            }
        }
        .frame(width: 320)
        .background {
            Rectangle() 
                .fill(.ultraThinMaterial)
                .opacity(0.9)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.01)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .light)
    }

    private var listHeight: CGFloat {
        let fullRows = min(emojis.count, Self.fullyVisibleRows)
        let hasPartialRow = emojis.count > Self.fullyVisibleRows
        let visibleSpacings = min(max(emojis.count - 1, 0), Self.fullyVisibleRows)

        return CGFloat(fullRows) * Self.rowHeight
            + (hasPartialRow ? Self.rowHeight * Self.partialRowFraction : 0)
            + CGFloat(visibleSpacings) * Self.rowSpacing
    }

    private func scrollToSelection(using proxy: ScrollViewProxy) {
        guard emojis.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(selectedIndex)
    }
}
