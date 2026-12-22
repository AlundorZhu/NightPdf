//
//  Platform.swift
//  NightPdf
//

// The few AppKit and UIKit types the shared code names, under one name each.
#if os(macOS)
import AppKit

typealias PlatformColor = NSColor
typealias PlatformView = NSView
#else
import UIKit

typealias PlatformColor = UIColor
typealias PlatformView = UIView
#endif
