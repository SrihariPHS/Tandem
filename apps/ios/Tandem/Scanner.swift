import SwiftUI
import VisionKit

/// Apple's own scanner, looking only for QR codes.
@MainActor
enum Scanner {
    static func scan(over parent: UIViewController?) async -> String? {
        guard let parent, DataScannerViewController.isSupported else { return nil }
        return await withCheckedContinuation { done in
            let host = ScannerHost { done.resume(returning: $0) }
            parent.present(host, animated: true)
        }
    }
}

final class ScannerHost: UINavigationController, DataScannerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private var finish: ((String?) -> Void)?
    private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)

    init(finish: @escaping (String?) -> Void) {
        self.finish = finish
        super.init(nibName: nil, bundle: nil)
        scanner.delegate = self
        scanner.title = "Point at the square code"
        scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.end(nil) })
        viewControllers = [scanner]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationController?.delegate = self
        do { try scanner.startScanning() } catch { end(nil) }
    }

    func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
        for case .barcode(let code) in items { if let text = code.payloadStringValue { return end(text) } }
    }

    func presentationControllerDidDismiss(_ controller: UIPresentationController) { end(nil) }

    private func end(_ value: String?) {
        guard let finish else { return }
        self.finish = nil
        scanner.stopScanning()
        dismiss(animated: true)
        finish(value)
    }
}
