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

/// The pages follow the system until switched to the other color.
enum PageAppearance: String {
    case automatic, light, dark

    func invertsPages(in colorScheme: ColorScheme) -> Bool {
        self == .dark || self == .automatic && colorScheme == .dark
    }
}

enum PageLayout: String {
    case continuous, horizontal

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
}
