import Darwin
import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate,
                         FlutterImplicitEngineDelegate,
                         UIDocumentPickerDelegate {

    private var folderPickerChannel: FlutterMethodChannel?
    private var folderPickerController: UIDocumentPickerViewController?
    private var pendingFolderPickerResult: FlutterResult?

    // MARK: - Application Lifecycle

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions:
            [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        return super.application(
            application,
            didFinishLaunchingWithOptions: launchOptions
        )
    }

    // MARK: - Flutter Engine Registration

    func didInitializeImplicitFlutterEngine(
        _ engineBridge: FlutterImplicitEngineBridge
    ) {
        GeneratedPluginRegistrant.register(
            with: engineBridge.pluginRegistry
        )

        let channel = FlutterMethodChannel(
            name: "sharecare/ios_folder_picker",
            binaryMessenger: engineBridge.applicationRegistrar.messenger()
        )

        folderPickerChannel = channel

        channel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "pickAndZipFolder" else {
                result(FlutterMethodNotImplemented)
                return
            }

            guard let self = self else {
                result(
                    FlutterError(
                        code: "unavailable",
                        message: "Folder picker is unavailable.",
                        details: nil
                    )
                )
                return
            }

            DispatchQueue.main.async {
                self.presentFolderPicker(result: result)
            }
        }
    }

    // MARK: - Folder Picker

    private func presentFolderPicker(
        result: @escaping FlutterResult
    ) {
        guard pendingFolderPickerResult == nil else {
            result(
                FlutterError(
                    code: "picker_busy",
                    message: "A folder selection is already active.",
                    details: nil
                )
            )
            return
        }

        guard #available(iOS 13.0, *) else {
            result(
                FlutterError(
                    code: "unsupported_ios_version",
                    message: "Folder selection requires iOS 13 or later.",
                    details: nil
                )
            )
            return
        }

        guard let presenter = topViewController() else {
            result(
                FlutterError(
                    code: "presentation_error",
                    message: "Could not open the folder picker.",
                    details: nil
                )
            )
            return
        }

        let picker: UIDocumentPickerViewController

        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [UTType.folder],
                asCopy: false
            )
        } else {
            picker = UIDocumentPickerViewController(
                documentTypes: ["public.folder"],
                in: .open
            )
        }

        picker.delegate = self
        picker.allowsMultipleSelection = false

        pendingFolderPickerResult = result
        folderPickerController = picker

        presenter.present(picker, animated: true)
    }

    // MARK: - Top View Controller

    @available(iOS 13.0, *)
    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first {
                $0.activationState == .foregroundActive
            }

        let root = scene?.windows
            .first(where: { $0.isKeyWindow })?
            .rootViewController

        return topMost(from: root)
    }

    private func topMost(
        from controller: UIViewController?
    ) -> UIViewController? {
        guard let controller = controller else {
            return nil
        }

        if let presented = controller.presentedViewController {
            return topMost(from: presented)
        }

        if let navigation = controller as? UINavigationController {
            return topMost(from: navigation.visibleViewController)
        }

        if let tab = controller as? UITabBarController {
            return topMost(from: tab.selectedViewController)
        }

        return controller
    }

    // MARK: - Document Picker Delegate

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]
    ) {
        guard let sourceURL = urls.first else {
            finishFolderPicker(
                with: FlutterError(
                    code: "empty_selection",
                    message: "No folder was selected.",
                    details: nil
                )
            )
            return
        }

        let folderName = Self.safeFolderName(
            sourceURL.lastPathComponent
        )

        copyDirectoryAsZipSnapshot(
            from: sourceURL,
            folderName: folderName
        ) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else {
                    if case .success(let zipURL) = outcome {
                        try? FileManager.default.removeItem(at: zipURL)
                    }
                    return
                }

                switch outcome {
                case .success(let zipURL):
                    self.finishFolderPicker(
                        with: [
                            "path": zipURL.path,
                            "folderName": folderName
                        ]
                    )

                case .failure(let error):
                    self.finishFolderPicker(
                        with: FlutterError(
                            code: "folder_copy_failed",
                            message: error.localizedDescription,
                            details: nil
                        )
                    )
                }
            }
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController
    ) {
        finishFolderPicker(with: nil)
    }

    // MARK: - Security-Scoped Folder Access

    private func copyDirectoryAsZipSnapshot(
        from sourceURL: URL,
        folderName: String,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        // Keep all provider I/O, snapshot creation, and file operations off
        // the main thread so the Flutter UI remains responsive.
        DispatchQueue.global(qos: .userInitiated).async {
            guard sourceURL.startAccessingSecurityScopedResource() else {
                let error = NSError(
                    domain: "ShareCareFolderPicker",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Could not obtain permission to access the selected folder."
                    ]
                )
                completion(.failure(error))
                return
            }

            defer {
                sourceURL.stopAccessingSecurityScopedResource()
            }

            let fileManager = FileManager.default
            let destinationURL = fileManager.temporaryDirectory
                .appendingPathComponent(
                    "sharecare_\(UUID().uuidString)_\(folderName).zip"
                )

            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var snapshotError: Error?

            coordinator.coordinate(
                readingItemAt: sourceURL,
                options: .forUploading,
                error: &coordinationError
            ) { coordinatedURL in
                do {
                    // For a directory, .forUploading gives us a ZIP snapshot.
                    // The provider removes that temporary URL when this
                    // accessor exits, so preserve it before returning.
                    try Self.cloneSnapshotOrCopy(
                        from: coordinatedURL,
                        to: destinationURL,
                        fileManager: fileManager
                    )
                } catch {
                    snapshotError = error
                }
            }

            if let error = coordinationError {
                try? fileManager.removeItem(at: destinationURL)
                completion(.failure(error))
                return
            }

            if let error = snapshotError {
                try? fileManager.removeItem(at: destinationURL)
                completion(.failure(error))
                return
            }

            do {
                let attributes = try fileManager.attributesOfItem(
                    atPath: destinationURL.path
                )
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0

                guard size > 0 else {
                    throw NSError(
                        domain: "ShareCareFolderPicker",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The folder ZIP snapshot is empty."
                        ]
                    )
                }
            } catch {
                try? fileManager.removeItem(at: destinationURL)
                completion(.failure(error))
                return
            }

            completion(.success(destinationURL))
        }
    }

    /// APFS can make a copy-on-write clone of the provider's temporary ZIP.
    /// This avoids reading and writing the entire archive a second time when
    /// both URLs are on a clone-capable volume. If cloning is unsupported
    /// (for example, across volumes), fall back to a normal file copy.
    private static func cloneSnapshotOrCopy(
        from sourceURL: URL,
        to destinationURL: URL,
        fileManager: FileManager
    ) throws {
        let cloneResult = sourceURL.path.withCString { sourcePath in
            destinationURL.path.withCString { destinationPath in
                Darwin.clonefile(sourcePath, destinationPath, 0)
            }
        }

        if cloneResult == 0 {
            return
        }

        // A failed clone should not leave a partial destination behind.
        try? fileManager.removeItem(at: destinationURL)
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
    }

    // MARK: - Helpers

    private static func safeFolderName(_ name: String) -> String {
        let invalidCharacters = CharacterSet(
            charactersIn: "<>:\"/\\|?*\u{0000}"
        )

        let cleaned = name
            .components(separatedBy: invalidCharacters)
            .joined(separator: "_")
            .trimmingCharacters(
                in: CharacterSet(charactersIn: ". ")
            )

        return cleaned.isEmpty ? "SharedFolder" : cleaned
    }

    private func finishFolderPicker(with value: Any?) {
        let callback = pendingFolderPickerResult

        pendingFolderPickerResult = nil
        folderPickerController = nil

        callback?(value)
    }
}
