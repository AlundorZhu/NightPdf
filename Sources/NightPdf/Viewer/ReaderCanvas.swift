//
//  ReaderCanvas.swift
//  NightPdf
//

import SwiftUI

/// The document view in the reader: hands it the model's document once, and
/// the display settings, search highlights and (on iOS) the bars on every
/// update.
@MainActor
struct ReaderCanvas {
    let model: ReaderModel
    let layout: PageLayout
    let invertsPages: Bool
    let highlights: SearchHighlights
    #if os(iOS)
    let hidesBars: Bool
    /// See `DocumentView.bottomObscuredHeight`.
    let bottomObscuredHeight: CGFloat
    /// The sidebar's, beside which the page and the navigation bar go.
    let sidebarWidth: CGFloat
    #endif

    func makeView() -> DocumentView {
        let view = DocumentView(frame: .zero)
        view.invertsPages = invertsPages
        model.attach(view, layout: layout)
        #if os(iOS)
        view.onBackgroundTap = { [weak model, weak view] in
            guard let model else { return }
            // While searching, a tap just puts the keyboard away so the page
            // can be read: the page takes it, for the keyboard shortcuts.
            if model.search?.isActive == true {
                view?.takeKeyboard()
                return
            }
            withAnimation(.easeInOut(duration: 0.2)) {
                model.hidesBars.toggle()
            }
        }
        #endif
        return view
    }

    func updateView(_ view: DocumentView) {
        view.layoutMode = layout
        // Once the keyboard and the rest have their new colors: a tile drawn
        // meanwhile has Core Animation lay them out on its own thread, and
        // UIKit stops the app there.
        if view.invertsPages != invertsPages {
            DispatchQueue.main.async { view.invertsPages = invertsPages }
        }
        view.highlights = highlights
        #if os(iOS)
        view.bottomObscuredHeight = bottomObscuredHeight
        // DocumentGroup's navigation controller, set here as it ignores
        // SwiftUI's toolbar visibility and has no other way to these.
        guard let navigation = sequence(first: view as UIResponder, next: \.next).lazy
            .compactMap({ ($0 as? UIViewController)?.navigationController }).first else { return }
        if navigation.isNavigationBarHidden != hidesBars {
            navigation.setNavigationBarHidden(hidesBars, animated: true)
        }
        navigation.additionalSafeAreaInsets.left = sidebarWidth
        let touches = view.ios.sidebarTouches
        touches.reader = navigation.topViewController?.view
        touches.frame = CGRect(x: 0, y: 0, width: sidebarWidth, height: navigation.navigationBar.frame.maxY)
        if touches.superview == nil { navigation.view.addSubview(touches) }
        // No renaming from the title, and no back button beside the reader's own.
        navigation.topViewController?.navigationItem.renameDelegate = nil
        navigation.topViewController?.navigationItem.backAction = nil
        // No Handoff: closing, UIKit takes the reader and its document off the
        // activity on two threads at once, which can crash.
        navigation.topViewController?.userActivity = nil
        // A swipe from the left opens the sidebar instead of going back.
        navigation.interactivePopGestureRecognizer?.isEnabled = false
        navigation.interactiveContentPopGestureRecognizer?.isEnabled = false
        #endif
    }
}

#if os(macOS)
extension ReaderCanvas: NSViewRepresentable {
    func makeNSView(context: Context) -> DocumentView {
        makeView()
    }

    func updateNSView(_ view: DocumentView, context: Context) {
        updateView(view)
    }
}
#else
extension ReaderCanvas: UIViewRepresentable {
    func makeUIView(context: Context) -> DocumentView {
        makeView()
    }

    func updateUIView(_ view: DocumentView, context: Context) {
        updateView(view)
    }
}
#endif
