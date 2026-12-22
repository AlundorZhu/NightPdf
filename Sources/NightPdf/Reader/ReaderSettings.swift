//
//  ReaderSettings.swift
//  NightPdf
//

import SwiftUI

/// How pages are shown, kept in the defaults: every window and the menu bar follow it.
struct DisplaySettings: DynamicProperty {
    @AppStorage("pageAppearance") var appearance = PageAppearance.automatic
    @AppStorage("pageLayout") var layout = PageLayout.continuous
}

enum PageAppearance: String, CaseIterable, Identifiable {
    case automatic, light, dark

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    func invertsPages(in colorScheme: ColorScheme) -> Bool {
        self == .dark || self == .automatic && colorScheme == .dark
    }

    static var options: some View {
        ForEach(allCases) { Text($0.title).tag($0) }
    }
}

enum PageLayout: String, CaseIterable, Identifiable {
    case continuous, horizontal

    var id: Self { self }

    var title: String {
        switch self {
        case .continuous: "Vertical Scrolling"
        case .horizontal: "Horizontal Scrolling"
        }
    }

    var systemImage: String {
        switch self {
        case .continuous: "arrow.up.and.down.text.horizontal"
        case .horizontal: "arrow.left.and.right.text.vertical"
        }
    }

    static var options: some View {
        ForEach(allCases) { Label($0.title, systemImage: $0.systemImage).tag($0) }
    }
}
