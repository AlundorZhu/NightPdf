//
//  ReaderSettings.swift
//  NightPdf
//

import Foundation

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
}
