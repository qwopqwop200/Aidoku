//
//  TitleView.swift
//  Aidoku
//
//  Created by Skitty on 12/30/24.
//

import SwiftUI

struct TitleView: View {
    let title: String
    var subtitle: String?
    var onTitleClick: (() -> Void)?

    var body: some View {
        if let onTitleClick {
            Button {
                onTitleClick()
            } label: {
                HStack {
                    titleView
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .padding(.horizontal)
            .buttonStyle(.plain)
        } else {
            HStack {
                titleView
                Spacer()
            }
            .padding(.horizontal)
        }
    }

    @ContentBuilder
    var titleView: some View {
        if let subtitle {
            VStack(alignment: .leading) {
                TranslatedTitleText(title, kind: .sourceLabel)
                    .font(.title3)
                    .fontWeight(.semibold)
                TranslatedTitleText(subtitle, kind: .sourceLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            TranslatedTitleText(title, kind: .sourceLabel)
                .font(.title3)
                .fontWeight(.semibold)
        }
    }
}
