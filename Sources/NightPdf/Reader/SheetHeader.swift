//
//  SheetHeader.swift
//  NightPdf
//

import SwiftUI

/// The top of a sheet: its title and a button that closes it. (A NavigationStack
/// there would inherit DocumentGroup's back button.)
struct SheetHeader<Title: View>: View {
    let doneIdentifier: String
    @ViewBuilder let title: Title

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            title
                .font(.headline)
            Spacer()
            Button("Done", systemImage: "xmark", role: .close) { dismiss() }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .labelStyle(.iconOnly)
                .controlSize(.large)
                .accessibilityIdentifier(doneIdentifier)
        }
        .padding([.horizontal, .top], 20)
        .padding(.bottom, 8)
    }
}
