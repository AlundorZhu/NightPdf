//
//  ReaderCanvas.swift
//  NightPdf
//

import SwiftUI

/// The document view in the reader: hands it the model's document once, and
/// the display settings, search highlights and (on iOS) the bars on every
/// update.
struct ReaderCanvas {
    let model: ReaderModel
    let layout: PageLayout
    let invertsPages: Bool
    let highlights: SearchHighlights
    #if os(iOS)
    let hidesBars: Bool
    /// See `DocumentView.bottomObscuredHeight`.
    let bottomObscuredHeight: CGFloat
    #endif

    func makeView() -> DocumentView {
        let view = DocumentView(frame: .zero)
        model.apply(invertsPages: invertsPages)
        model.attach(view, layout: layout)
        #if os(iOS)
        view.onBackgroundTap = { [weak model] in
            guard let model else { return }
            // While searching, a tap just puts the keyboard away so the page can be read.
            if model.search?.isActive == true {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                return
            }
            withAnimation(.easeInOut(duration: 0.2)) {
                model.isChromeHidden.toggle()
            }
        }
        #endif
        return view
    }

    func updateView(_ view: DocumentView) {
        model.apply(invertsPages: invertsPages)
        view.layoutMode = layout
        view.invertsPages = model.invertsPages
        view.highlights = highlights
        #if os(iOS)
        view.bottomObscuredHeight = bottomObscuredHeight
        // DocumentGroup's navigation controller ignores SwiftUI's toolbar visibility.
        if let navigation = Self.navigationController(of: view), navigation.isNavigationBarHidden != hidesBars {
            navigation.setNavigationBarHidden(hidesBars, animated: true)
        }
        #endif
    }

    #if os(iOS)
    /// The navigation controller of the view controller the view is in, if any.
    private static func navigationController(of view: UIView) -> UINavigationController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController, let navigation = controller.navigationController {
                return navigation
            }
            responder = next
        }
        return nil
    }
    #endif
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
