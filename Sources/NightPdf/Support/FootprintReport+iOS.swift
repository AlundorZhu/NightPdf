//
//  FootprintReport+iOS.swift
//  NightPdf
//

#if os(iOS)
import Darwin
import UIKit

/// `-testFootprint YES` (the UI memory tests, which also run against Release
/// builds): a one-point window on every scene, with an accessibility element
/// "test.footprint" whose value is the app's physical footprint and its peak
/// since launch, in bytes ("<now> <peak>"), read when the test asks. On a
/// device the test runner can't read another process's footprint itself.
@MainActor
enum FootprintReport {
    private static var windows: [UIWindow] = []

    static func installIfRequested() {
        guard UserDefaults.standard.bool(forKey: "testFootprint") else { return }
        NotificationCenter.default.addObserver(forName: UIScene.willConnectNotification, object: nil,
                                               queue: .main) { note in
            let scene = note.object as? UIWindowScene
            MainActor.assumeIsolated {
                guard let scene else { return }
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
                window.windowLevel = .normal + 1
                window.isUserInteractionEnabled = false
                window.addSubview(FootprintView(frame: window.bounds))
                window.isHidden = false
                windows.append(window)
            }
        }
    }

    /// What the system's memory limits count, and its highest since launch.
    nonisolated static var current: (now: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
    }
}

private final class FootprintView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityIdentifier = "test.footprint"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var accessibilityValue: String? {
        get {
            let footprint = FootprintReport.current
            return "\(footprint.now) \(footprint.peak)"
        }
        set {}
    }
}
#endif
