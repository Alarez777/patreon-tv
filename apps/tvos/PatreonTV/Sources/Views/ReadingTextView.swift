//
//  ReadingTextView.swift
//  PatreonTV
//
//  Long-form text that can be read on tvOS. A focus-driven ScrollView only
//  scrolls when focus moves, so one Text taller than the screen is unreachable
//  below the fold. Split it into reading-sized blocks and make each block a
//  plain focusable row (same pattern as PollSection), so up/down swipes advance
//  through the text while the ScrollView follows.
//

import Foundation
import SwiftUI

struct ReadingTextView: View {

    /// Pre-split in `init` so re-evaluating the body (for example when focus
    /// moves between blocks) never repeats the split.
    private let blocks: [AttributedString]
    /// True once the body needs more than four rendered lines: even a single
    /// split block must then be focusable so the ScrollView can bring it in.
    private let usesBlocks: Bool
    private let font: Font
    private let color: Color
    private let spacing: CGFloat

    /// Space between text and the edge of the focus highlight. Callers that
    /// want the text at the page margin subtract this from their own
    /// horizontal padding (PostDetail uses 44 + 16 = 60).
    private static let rowInset: CGFloat = 16

    @FocusState private var focusedBlock: Int?

    init(
        text: AttributedString,
        font: Font = .body,
        color: Color = PatreonColors.primaryText.opacity(0.9),
        maxLines: Int = 14,
        maxCharacters: Int = 1000,
        charactersPerLine: Int = 80,
        spacing: CGFloat = 10
    ) {
        let blocks = ReadingTextBlocks.split(
            text,
            maxLines: maxLines,
            maxCharacters: maxCharacters
        )
        self.blocks = blocks
        self.usesBlocks = blocks.count > 1 || ReadingTextBlocks.requiresBlockReader(
            text,
            charactersPerLine: charactersPerLine
        )
        self.font = font
        self.color = color
        self.spacing = spacing
    }

    var body: some View {
        Group {
            // Up to four lines remain a plain inline Text (no extra focus
            // stop). Anything longer, even one block, becomes focusable rows.
            if usesBlocks, !blocks.isEmpty {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(blocks.indices, id: \.self) { index in
                        blockRow(blocks[index], index: index)
                    }
                }
                .focusSection()
            } else if let block = blocks.first {
                styledText(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A plain focusable row: no Button, so Select does nothing and the block
    /// keeps its text semantics. The surface and the brand bar only show where
    /// the reader is while the ScrollView scrolls it into view.
    private func blockRow(_ block: AttributedString, index: Int) -> some View {
        styledText(block)
            .padding(.vertical, 8)
            .background(
                focusedBlock == index
                    ? PatreonColors.cardSurface.opacity(0.9)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(alignment: .leading) {
                if focusedBlock == index {
                    Capsule()
                        .fill(PatreonColors.brand)
                        .frame(width: 4)
                        .padding(.vertical, 6)
                }
            }
            .contentShape(Rectangle())
            .focusable()
            .focusEffectDisabled()
            .focused($focusedBlock, equals: index)
    }

    private func styledText(_ block: AttributedString) -> some View {
        Text(block)
            .font(font)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Self.rowInset)
    }
}
