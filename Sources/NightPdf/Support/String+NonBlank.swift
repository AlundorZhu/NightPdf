//
//  String+NonBlank.swift
//  NightPdf
//

import Foundation

extension String {
    /// Nil for a text of only whitespace.
    var nonBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
