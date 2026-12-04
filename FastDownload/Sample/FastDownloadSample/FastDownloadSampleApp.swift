import FastDownload
import SwiftUI
import UIKit

final class BackgroundEvents: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let finish = CompletionBox(completionHandler)
        FastDownloader.handleEventsForBackgroundURLSession(identifier: identifier) {
            finish.call()
        }
    }
}

/// 系统回调不是 Sendable，包一层再交给下载器。
private final class CompletionBox: @unchecked Sendable {
    private let completion: () -> Void

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func call() {
        completion()
    }
}

@main
struct FastDownloadSampleApp: App {
    @UIApplicationDelegateAdaptor(BackgroundEvents.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            DownloadSampleView()
        }
    }
}
