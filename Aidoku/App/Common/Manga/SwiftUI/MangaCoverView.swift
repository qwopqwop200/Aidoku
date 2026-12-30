//
//  MangaCoverView.swift
//  Aidoku
//
//  Created by Skitty on 9/8/23.
//

import AidokuRunner
import SwiftUI
import Nuke
import NukeUI

struct MangaCoverView: View {
    var source: AidokuRunner.Source?

    let coverImage: String
    var width: CGFloat?
    var height: CGFloat?
    var downsampleWidth: CGFloat?
    var contentMode: ContentMode = .fill
    var placeholder = "MangaPlaceholder"
    var bookmarked: Bool = false
    var pageCount: Int?
    var animation: Animation? = .default

    @AppStorage("Appearance.showPageCount") private var showPageCount = true

    var body: some View {
        SourceImageView(
            source: source,
            imageUrl: coverImage,
            width: width,
            height: height,
            downsampleWidth: downsampleWidth,
            contentMode: contentMode,
            placeholder: placeholder,
            animation: animation
        )
        .overlay(
            bookmarkView,
            alignment: .topTrailing
        )
        .overlay(
            pageCountView,
            alignment: .topLeading
        )
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color(UIColor.quaternarySystemFill), lineWidth: 1)
        )
    }

    @ContentBuilder
    var bookmarkView: some View {
        if bookmarked {
            Image("bookmark")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(.tint)
                .frame(width: 17, height: 27, alignment: .topTrailing)
                .padding(.trailing, 8)
        } else {
            EmptyView()
        }
    }

    @ContentBuilder
    var pageCountView: some View {
        if showPageCount, let pageCount, pageCount > 0 {
            Text("\(pageCount)P")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                .padding(4)
        } else {
            EmptyView()
        }
    }
}
