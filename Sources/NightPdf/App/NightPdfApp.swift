//
//  NightPdfApp.swift
//  NightPdf
//
//  Created by ZIQIANG ZHU on 10/11/26.
//

import SwiftUI

@main
struct NightPdfApp: App {
    #if DEBUG
    /// A launch flag for tests; Release builds don't have it.
    init() {
        if CommandLine.arguments.contains("-resetState"), let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
    }
    #endif

    var body: some Scene {
        DocumentGroup(viewing: PDFFile.self) { file in
            ReaderView(data: file.document.data, fileURL: file.fileURL)
        }
        .defaultSize(width: 1440, height: 900)
        #if os(macOS)
        .commandsRemoved()   // its Open… and an empty "NSMenuItem"; ReaderCommands has Open…
        #endif
        .commands {
            ReaderCommands()
            #if os(macOS)
            SidebarCommands()   // View > Show Sidebar, ⌃⌘S
            #endif
        }
        #if os(macOS)
        // Never shown: brings the standard menus back, which `commandsRemoved` takes too.
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .appSettings) {} }
        #endif
    }
}
