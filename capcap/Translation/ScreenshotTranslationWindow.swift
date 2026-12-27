import AppKit
import UniformTypeIdentifiers

/// Shows a screenshot where it was captured, with its text replaced by the
/// translation, plus a small toolbar to change, copy, save, or pin the result.
final class ScreenshotTranslationWindow: NSPanel {
    private static var current: ScreenshotTranslationWindow?
    private static let gap: CGFloat = 8
    private static let toolbarInset: CGFloat = 6

    private let original: NSImage
    private let anchorScreen: NSScreen
    private var translated: NSImage?
    private var translatedText = ""
    private var showsOriginal = false

    private var fragments: [RecognizedTextLine]?
    private var task: Task<Void, Never>?
    private var selectedTarget = Defaults.translationTargetLanguage
    /// Set when the user picks a service here, which turns off the fallback.
    private var selectedKind: TranslationProviderKind?
    private let appleProvider = AppleTranslationSessionProviderFactory.makeProvider()

    private let imageView = ScreenshotImageView()
    private let toolbarSurface = AdaptiveChromeSurfaceView(
        style: .panel, cornerRadius: FloatingControlChrome.cornerRadius,
        borderWidth: FloatingControlChrome.borderWidth
    )
    private let toolbarStack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let statusButton = makeSmallButton("", action: #selector(statusButtonTapped))
    private let statusRow = NSStackView()
    private let languagePopup = NSPopUpButton()
    private let providerPopup = NSPopUpButton()
    private let toggleButton = NSButton()
    private let copyTextButton = NSButton()
    private var statusAction: (() -> Void)?

    // MARK: Presentation

    static func present(image: NSImage, anchorRect: NSRect, screen: NSScreen) {
        current?.dismiss()
        let window = ScreenshotTranslationWindow(image: image, anchorRect: anchorRect, screen: screen)
        current = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Runs alongside text recognition, so the connection is ready sooner.
        FreeTranslationProvider.prewarmConnection()
        window.start()
    }

    private init(image: NSImage, anchorRect: NSRect, screen: NSScreen) {
        original = image
        anchorScreen = screen
        super.init(contentRect: anchorRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        animationBehavior = .none
        buildUI()
        layoutContents(imageFrame: initialImageFrame(anchorRect: anchorRect))
    }

    override var canBecomeKey: Bool { true }

    func dismiss() {
        task?.cancel()
        appleProvider?.cancel()
        orderOut(nil)
        if Self.current === self { Self.current = nil }
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            dismiss()
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "c": copyImageTapped(); return true
            case "s": saveTapped(); return true
            case "w": dismiss(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: UI

    private func buildUI() {
        let root = NSView()
        contentView = root

        // Apple's translation session only exists inside a hosted view.
        if let host = appleProvider?.hostView {
            host.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            root.addSubview(host)
        }
        imageView.image = original
        root.addSubview(imageView)
        root.addSubview(toolbarSurface)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .labelColor
        statusLabel.preferredMaxLayoutWidth = 300
        statusButton.target = self
        statusRow.setViews([spinner, statusLabel, statusButton], in: .leading)
        statusRow.spacing = 8

        for popup in [languagePopup, providerPopup] {
            popup.isBordered = false
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 11)
            popup.target = self
        }
        languagePopup.action = #selector(languageChanged)
        providerPopup.action = #selector(providerChanged)
        languagePopup.addItem(withTitle: L10n.screenshotTranslationAutomatic)
        for language in TranslationLanguage.allCases {
            languagePopup.addItem(withTitle: language.displayName)
            languagePopup.lastItem?.representedObject = language.rawValue
            if language == selectedTarget { languagePopup.select(languagePopup.lastItem) }
        }

        configureIconButton(toggleButton, symbolName: "eye", label: L10n.screenshotTranslationShowOriginal)
        toggleButton.target = self
        toggleButton.action = #selector(toggleTapped)
        configureIconButton(copyTextButton, symbolName: "text.quote", label: L10n.screenshotTranslationCopyText)
        copyTextButton.target = self
        copyTextButton.action = #selector(copyTextTapped)

        let buttons = NSStackView(views: [
            languagePopup, providerPopup, toggleButton, copyTextButton,
            makeButton("square.and.arrow.down", L10n.tipSave, #selector(saveTapped)),
            makeButton("pin", L10n.tipPin, #selector(pinTapped)),
            makeButton("doc.on.doc", L10n.tipConfirm, #selector(copyImageTapped)),
            makeButton("xmark", L10n.imageMergeClose, #selector(closeTapped)),
        ])
        buttons.spacing = 4

        toolbarStack.orientation = .vertical
        toolbarStack.alignment = .leading
        toolbarStack.spacing = 6
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbarStack.setViews([statusRow, buttons], in: .top)
        toolbarSurface.addSubview(toolbarStack)
        NSLayoutConstraint.activate([
            toolbarStack.leadingAnchor.constraint(equalTo: toolbarSurface.leadingAnchor, constant: Self.toolbarInset),
            toolbarStack.topAnchor.constraint(equalTo: toolbarSurface.topAnchor, constant: Self.toolbarInset),
        ])
        reloadProviders(selecting: nil)
        updateResultControls()
    }

    private func makeButton(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let button = NSButton()
        configureIconButton(button, symbolName: symbol, label: label)
        button.target = self
        button.action = action
        return button
    }

    private func reloadProviders(selecting kind: TranslationProviderKind?) {
        providerPopup.removeAllItems()
        for usable in TranslationConfigStore.usableKinds() {
            providerPopup.addItem(withTitle: usable.displayName)
            providerPopup.lastItem?.representedObject = usable.rawValue
            if usable == kind { providerPopup.select(providerPopup.lastItem) }
        }
        providerPopup.isHidden = providerPopup.numberOfItems == 0
    }

    private func updateResultControls() {
        toggleButton.isEnabled = translated != nil
        copyTextButton.isEnabled = !translatedText.isEmpty
        let label = showsOriginal
            ? L10n.screenshotTranslationShowTranslation : L10n.screenshotTranslationShowOriginal
        toggleButton.toolTip = label
        toggleButton.setAccessibilityLabel(label)
        toggleButton.image = NSImage(
            systemSymbolName: showsOriginal ? "eye.slash" : "eye", accessibilityDescription: label
        )
        imageView.image = visibleImage
    }

    private var visibleImage: NSImage { showsOriginal ? original : translated ?? original }

    // MARK: Layout

    /// Covers the captured area, scaled down only when it exceeds the screen.
    private func initialImageFrame(anchorRect: NSRect) -> NSRect {
        let visible = anchorScreen.visibleFrame
        let source = original.size.width > 0 && original.size.height > 0 ? original.size : anchorRect.size
        let width = anchorRect.width > 0 ? anchorRect.width : source.width
        var size = NSSize(width: width, height: width * source.height / max(source.width, 1))
        let scale = min(1, anchorScreen.frame.width / max(size.width, 1),
                        anchorScreen.frame.height / max(size.height, 1))
        size = NSSize(width: max(1, size.width * scale), height: max(1, size.height * scale))

        var origin = NSPoint(x: anchorRect.minX, y: anchorRect.maxY - size.height)
        if abs(size.height - anchorRect.height) > 1 {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
            origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        }
        return NSRect(origin: origin, size: size)
    }

    private func layoutContents(imageFrame: NSRect) {
        toolbarStack.layoutSubtreeIfNeeded()
        let content = toolbarStack.fittingSize
        let size = NSSize(width: ceil(content.width) + Self.toolbarInset * 2,
                          height: ceil(content.height) + Self.toolbarInset * 2)
        let visible = (screen ?? anchorScreen).visibleFrame

        var origin = NSPoint(x: imageFrame.maxX - size.width, y: imageFrame.minY - Self.gap - size.height)
        if origin.y < visible.minY { origin.y = imageFrame.maxY + Self.gap }
        if origin.y + size.height > visible.maxY {
            origin.y = max(imageFrame.minY, visible.minY) + Self.gap
        }
        origin.x = max(visible.minX + 4, min(origin.x, visible.maxX - size.width - 4))
        let toolbarFrame = NSRect(origin: origin, size: size)

        let frame = imageFrame.union(toolbarFrame).integral
        setFrame(frame, display: false)
        imageView.frame = imageFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        toolbarSurface.frame = toolbarFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        contentView?.needsDisplay = true
        displayIfNeeded()
        invalidateShadow()
    }

    /// The user may have dragged the window, so measure from where it is now.
    private var imageScreenFrame: NSRect {
        imageView.frame.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    private func setStatus(_ text: String?, isBusy: Bool = false,
                           button: String? = nil, action: (() -> Void)? = nil) {
        statusRow.isHidden = text == nil
        statusLabel.stringValue = text ?? ""
        if isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !isBusy
        statusButton.isHidden = button == nil
        statusButton.title = button ?? ""
        statusAction = action
        layoutContents(imageFrame: imageScreenFrame)
    }

    // MARK: Translation

    private func start() {
        task?.cancel()
        translated = nil
        translatedText = ""
        showsOriginal = false
        updateResultControls()
        setStatus(fragments == nil ? L10n.ocrRecognizing : L10n.ocrTranslating, isBusy: true)
        task = Task { @MainActor [weak self] in
            do {
                try await self?.run()
            } catch is CancellationError {
                // Closed, or restarted with another language or service.
            } catch {
                guard !Task.isCancelled else { return }
                self?.showFailure(error)
            }
        }
    }

    @MainActor
    private func run() async throws {
        guard let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw OCRProviderError.image
        }
        let found: [RecognizedTextLine]
        if let fragments {
            found = fragments
        } else {
            found = try await recognize()
            try Task.checkCancellation()
            fragments = found
        }

        let fullText = found.map(\.text).joined(separator: "\n")
        guard !fullText.isEmpty else {
            setStatus(L10n.ocrNoText)
            return
        }
        let kinds = TranslationConfigStore.usableKinds()
        if Defaults.translationDictionaryMode,
           OCRTranslatePanel.singleDictionaryWord(in: fullText) != nil,
           kinds.contains(where: { !$0.isDirectTranslationAPI }) {
            // A dictionary entry is a card of details, not replacement text.
            let anchor = imageScreenFrame
            dismiss()
            OCRTranslatePanel.presentScreenshotTranslation(
                image: original, anchorRect: anchor, screen: anchorScreen
            )
            return
        }
        guard !kinds.isEmpty else {
            setStatus("\(L10n.ocrNoProviderTitle)\n\(L10n.ocrNoProviderHint)",
                      button: L10n.ocrOpenSettings) { [weak self] in
                SettingsWindowController.shared.showAsSettings()
                self?.dismiss()
            }
            return
        }

        setStatus(L10n.ocrTranslating, isBusy: true)
        let blocks = ScreenshotTextBlock.blocks(
            from: found, imageSize: CGSize(width: cgImage.width, height: cgImage.height)
        )
        // Numbers and symbols read the same in every language.
        let translatable = blocks.filter { $0.text.contains(where: \.isLetter) }
        let texts = translatable.map(\.text)
        let target: TranslationLanguage
        if let selectedTarget {
            target = selectedTarget
        } else {
            target = await TranslationDirectionResolver.automaticTarget(
                for: fullText, preferredTarget: .appDefault
            )
        }

        let (outcome, kind) = try await translate(texts, target: target, kinds: kinds)
        try Task.checkCancellation()

        let replacements = zip(translatable, outcome.texts).compactMap { block, result in
            let text = (result ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text == block.text
                ? nil : ScreenshotTextReplacer.Replacement(lines: block.lines, text: text)
        }
        let rendered = await Task.detached(priority: .userInitiated) {
            ScreenshotTextReplacer.render(replacements, on: cgImage)
        }.value
        try Task.checkCancellation()
        guard let rendered else { throw OCRProviderError.image }

        translated = NSImage(cgImage: rendered, size: original.size)
        translatedText = zip(texts, outcome.texts).map { $1 ?? $0 }.joined(separator: "\n")
        reloadProviders(selecting: kind)
        updateResultControls()
        if outcome.texts.contains(where: { $0 == nil }) {
            setStatus(L10n.screenshotTranslationPartial, button: L10n.ocrRetry) { [weak self] in self?.start() }
        } else {
            setStatus(nil)
        }
    }

    /// Follows the OCR service chosen in Settings. Services that return text
    /// without positions cannot be drawn in place, so Apple's OCR locates it.
    @MainActor
    private func recognize() async throws -> [RecognizedTextLine] {
        if Defaults.ocrProviderKind != .apple, Defaults.ocrProviderKind.hasGeometry {
            let lines = try await OCRService.recognizeResult(image: original).lines
            let placed = lines.filter { $0.boundingBox.width > 0 && $0.boundingBox.height > 0 }
            if !placed.isEmpty { return placed }
        }
        return try await OCRService.recognizeFragments(image: original)
    }

    /// Tries enabled services in the order set in Settings. Each one only gets
    /// the texts still missing, so a partial failure keeps what already worked.
    /// Throws the first failure if nothing could be translated.
    @MainActor
    private func translate(
        _ texts: [String], target: TranslationLanguage, kinds: [TranslationProviderKind]
    ) async throws -> (TranslationBatcher.Outcome, TranslationProviderKind?) {
        var outcome = TranslationBatcher.Outcome(texts: texts.map { _ in nil }, error: nil)
        guard !texts.isEmpty else { return (outcome, kinds.first) }
        var usedKind: TranslationProviderKind?
        for kind in selectedKind.map({ [$0] }) ?? kinds {
            let missing = texts.indices.filter { outcome.texts[$0] == nil }
            guard !missing.isEmpty else { break }
            let sources = missing.map { texts[$0] }
            let attempt: TranslationBatcher.Outcome
            if kind.isAppleTranslation {
                attempt = await translateWithApple(sources, target: target)
            } else {
                attempt = await TranslationBatcher.translate(
                    sources, target: target, kind: kind, config: TranslationConfigStore.load(kind)
                )
            }
            try Task.checkCancellation()
            for (index, text) in zip(missing, attempt.texts) { outcome.texts[index] = text }
            if outcome.error == nil { outcome.error = attempt.error }
            if usedKind == nil, attempt.texts.contains(where: { $0 != nil }) { usedKind = kind }
        }
        guard usedKind != nil else { throw outcome.error ?? TranslationServiceError.badResponse }
        return (outcome, usedKind)
    }

    /// Runs on this Mac, so there is no request size to stay within.
    @MainActor
    private func translateWithApple(
        _ texts: [String], target: TranslationLanguage
    ) async -> TranslationBatcher.Outcome {
        do {
            guard let appleProvider else { throw TranslationServiceError.appleTranslationUnavailable }
            let results = try await appleProvider.translate(texts: texts, target: target)
            return .init(texts: results, error: nil)
        } catch {
            return .init(texts: texts.map { _ in nil }, error: error)
        }
    }

    private func showFailure(_ error: Error) {
        let message = "\(L10n.ocrTranslateFailedPrefix) \(error.localizedDescription.prefix(300))"
        if case TranslationServiceError.appleLanguageNotInstalled = error {
            setStatus(message, button: L10n.translationDownloadLanguages) { [weak self] in
                AppleTranslationLanguageSettings.open()
                // Offer a retry for when the download has finished.
                self?.setStatus(message, button: L10n.ocrRetry) { [weak self] in self?.start() }
            }
        } else {
            setStatus(message, button: L10n.ocrRetry) { [weak self] in self?.start() }
        }
    }

    // MARK: Actions

    @objc private func statusButtonTapped() { statusAction?() }

    @objc private func languageChanged() {
        let raw = languagePopup.selectedItem?.representedObject as? String
        selectedTarget = raw.flatMap(TranslationLanguage.init(rawValue:))
        Defaults.translationTargetLanguage = selectedTarget
        start()
    }

    @objc private func providerChanged() {
        let raw = providerPopup.selectedItem?.representedObject as? String
        selectedKind = raw.flatMap(TranslationProviderKind.init(rawValue:))
        start()
    }

    @objc private func toggleTapped() {
        showsOriginal.toggle()
        updateResultControls()
    }

    @objc private func copyTextTapped() {
        guard !translatedText.isEmpty else { return }
        ClipboardManager.copyToClipboard(text: translatedText)
        ToastWindow.show(message: L10n.ocrCopied, on: screen ?? anchorScreen)
    }

    @objc private func copyImageTapped() {
        ClipboardManager.copyToClipboard(image: visibleImage)
        ToastWindow.show(message: L10n.ocrCopied, on: screen ?? anchorScreen)
        dismiss()
    }

    @objc private func pinTapped() {
        PinLauncher.pin(image: visibleImage, at: imageScreenFrame.origin)
        dismiss()
    }

    @objc private func closeTapped() { dismiss() }

    @objc private func saveTapped() {
        let image = visibleImage
        guard Defaults.askSaveLocation else {
            write(image, to: nil)
            return
        }
        let quality = Defaults.screenshotSaveQuality
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: quality.fileExtension) ?? .png]
        panel.canCreateDirectories = true
        panel.directoryURL = Defaults.screenshotSaveDirectory
        panel.nameFieldStringValue = FilenameTemplate.imageFileName(
            for: image, fileExtension: quality.fileExtension, consumeCounters: false
        )
        // This window floats, so the save panel must sit above it.
        panel.level = .modalPanel
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.write(image, to: url)
        }
    }

    private func write(_ image: NSImage, to chosen: URL?) {
        let targetScreen = screen ?? anchorScreen
        ImageOutputEncoder.encodeAsync(image: image, quality: Defaults.screenshotSaveQuality) { [weak self] result in
            guard case .success(let output) = result else {
                ToastWindow.show(message: L10n.screenshotCompressionFailed, on: targetScreen, duration: 3)
                return
            }
            do {
                let destination = try chosen ?? SaveDestination.uniqueFile(
                    in: Defaults.screenshotSaveDirectory,
                    fileName: FilenameTemplate.imageFileName(
                        for: image, fileExtension: output.fileExtension, imageSize: output.pixelSize
                    )
                )
                try output.data.write(to: destination, options: .atomic)
                let folder = SaveDestination.displayPath(destination.deletingLastPathComponent())
                ToastWindow.show(message: L10n.screenshotSaved(to: folder), on: targetScreen)
                if Defaults.autoRevealSavedFiles {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
                self?.dismiss()
            } catch {
                ToastWindow.show(
                    message: L10n.screenshotSaveFailed(error.localizedDescription),
                    on: targetScreen, duration: 3.5
                )
            }
        }
    }
}

private final class ScreenshotImageView: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }

    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high
        image?.draw(in: bounds)
    }
}
