import Observation
import SwiftUI
import UIKit

/// Observable UI state bridged cleanly from `UIInputViewController` into SwiftUI without recreating the root view.
@MainActor
@Observable
final class KeyboardDocumentState {
    var isSecureField = false
    var returnKeyTitle = KeyboardL10n.tr("kb.key.return")
    var canUndoInsertion = false
    var showsNextKeyboardButton = false
    var isLandscape = false
    var openAppFailed = false
}

/// Weak reference holder so SwiftUI closures / async `openURL` callbacks can never dereference a deallocated controller.
@MainActor
private final class WeakKeyboardControllerBox {
    weak var controller: KeyboardViewController?
    init(_ controller: KeyboardViewController) { self.controller = controller }
}

final class KeyboardViewController: UIInputViewController {
    private let bridgeClient = KeyboardBridgeClient()
    private let documentState = KeyboardDocumentState()
    private var hostingController: UIHostingController<VokelKeyboardRootView>?
    private var heightConstraint: NSLayoutConstraint?

    private var isKeyboardVisible = false
    private var activeOwnedDictationID: String?
    private var dictationStartDocumentID: UUID?
    private var lastInsertedText: String?
    private var lastInsertedDocumentID: UUID?
    private var lastInsertionGraceUntil: Date?
    private var backspaceTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()

        bridgeClient.onDeliverFinalText = { [weak self] rawText, finalDictationID in
            self?.handleDeliveredFinalText(rawText, finalDictationID: finalDictationID)
        }

        refreshDocumentTraits()

        let root = VokelKeyboardRootView(
            client: bridgeClient,
            documentState: documentState,
            controllerBox: WeakKeyboardControllerBox(self)
        )
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        self.hostingController = host

        let hc = view.heightAnchor.constraint(equalToConstant: DesignTokens.Keyboard.portraitHeight)
        hc.priority = .defaultHigh
        hc.isActive = true
        self.heightConstraint = hc
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isKeyboardVisible = true
        documentState.openAppFailed = false
        refreshDocumentTraits()
        updateAdaptiveHeight()
        bridgeClient.startMonitoring(hasFullAccess: hasFullAccess)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isKeyboardVisible = false
        stopBackspaceRepeat()
        let owned = activeOwnedDictationID
        activeOwnedDictationID = nil
        dictationStartDocumentID = nil
        bridgeClient.cancelDictationOnDisappear(dictationID: owned)
        bridgeClient.stopMonitoring()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateAdaptiveHeight()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        if let grace = lastInsertionGraceUntil, Date() <= grace {
            refreshUndoAvailability()
        } else {
            invalidateUndoState()
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        let inGrace = lastInsertionGraceUntil.map { Date() <= $0 } ?? false
        if !inGrace && !undoContextMatchesCurrentCursor() {
            invalidateUndoState()
        }
        refreshDocumentTraits()
        if (textDocumentProxy.documentContextBeforeInput ?? "").isEmpty {
            stopBackspaceRepeat()
        }
    }

    private func updateAdaptiveHeight() {
        let width = view.bounds.width
        let landscape = width > 500 && UIDevice.current.userInterfaceIdiom == .phone
        if documentState.isLandscape != landscape {
            documentState.isLandscape = landscape
        }
        let targetHeight = landscape ? DesignTokens.Keyboard.landscapeHeight : DesignTokens.Keyboard.portraitHeight
        if heightConstraint?.constant != targetHeight {
            heightConstraint?.constant = targetHeight
        }
    }

    private func refreshDocumentTraits() {
        documentState.isSecureField = (textDocumentProxy.isSecureTextEntry == true)
        documentState.returnKeyTitle = localizedReturnKeyLabel(for: textDocumentProxy.returnKeyType)
        documentState.showsNextKeyboardButton = needsInputModeSwitchKey
        refreshUndoAvailability()
    }

    private func invalidateUndoState() {
        lastInsertedText = nil
        lastInsertedDocumentID = nil
        lastInsertionGraceUntil = nil
        documentState.canUndoInsertion = false
    }

    private func undoContextMatchesCurrentCursor() -> Bool {
        guard let inserted = lastInsertedText, !inserted.isEmpty,
              let docID = lastInsertedDocumentID,
              textDocumentProxy.documentIdentifier == docID else {
            return false
        }
        // Never allow Undo when text is selected (first deleteBackward would wipe the user's selection!).
        if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
            return false
        }
        // Strict exact suffix match guarantees Undo can never over-delete pre-existing text if host truncated insertion.
        guard let before = textDocumentProxy.documentContextBeforeInput,
              before.hasSuffix(inserted) else {
            return false
        }
        return true
    }

    private func refreshUndoAvailability() {
        documentState.canUndoInsertion = undoContextMatchesCurrentCursor()
    }

    private func localizedReturnKeyLabel(for type: UIReturnKeyType?) -> String {
        switch type {
        case .send: return KeyboardL10n.tr("kb.return.send")
        case .search: return KeyboardL10n.tr("kb.return.search")
        case .go: return KeyboardL10n.tr("kb.return.go")
        case .done: return KeyboardL10n.tr("kb.return.done")
        case .next: return KeyboardL10n.tr("kb.return.next")
        default: return KeyboardL10n.tr("kb.key.return")
        }
    }

    /// Mint a fresh one-time Keychain nonce whenever requesting `vokel://keyboard-arm` so external links cannot arm the mic.
    func makeArmHostAppURL() -> URL? {
        guard hasFullAccess else {
            return URL(string: "vokel://keyboard-setup")
        }
        let nonce = VokelSharedKeychain.issueArmNonce()
        var comps = URLComponents()
        comps.scheme = "vokel"
        comps.host = "keyboard-arm"
        comps.queryItems = [URLQueryItem(name: "nonce", value: nonce)]
        return comps.url
    }

    func openHostAppFallback(url: URL) {
        guard let ctx = extensionContext else {
            documentState.openAppFailed = true
            return
        }
        ctx.open(url) { [weak self] success in
            Task { @MainActor [weak self] in
                if !success {
                    self?.documentState.openAppFailed = true
                }
            }
        }
    }

    func switchToNextKeyboard() {
        advanceToNextInputMode()
    }

    func startDictation(onNeedsArm: @escaping @MainActor () -> Void) {
        let dictationID = UUID().uuidString
        activeOwnedDictationID = dictationID
        dictationStartDocumentID = textDocumentProxy.documentIdentifier
        documentState.openAppFailed = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await self.bridgeClient.startDictation(dictationID: dictationID)
            if !started {
                if self.activeOwnedDictationID == dictationID {
                    self.activeOwnedDictationID = nil
                    self.dictationStartDocumentID = nil
                }
                if self.bridgeClient.connectionState == .cold {
                    onNeedsArm()
                }
            }
        }
    }

    func stopDictation() {
        let owned = activeOwnedDictationID
        Task { @MainActor [weak self] in
            await self?.bridgeClient.stopDictationAndInsert(dictationID: owned)
        }
    }

    func cancelDictation() {
        let owned = activeOwnedDictationID
        activeOwnedDictationID = nil
        dictationStartDocumentID = nil
        Task { @MainActor [weak self] in
            await self?.bridgeClient.cancelDictation(dictationID: owned)
        }
    }

    func disarmSession() {
        activeOwnedDictationID = nil
        dictationStartDocumentID = nil
        Task { @MainActor [weak self] in
            await self?.bridgeClient.disarmStandby()
        }
    }

    private func handleDeliveredFinalText(_ rawText: String, finalDictationID: String?) {
        defer {
            activeOwnedDictationID = nil
            dictationStartDocumentID = nil
        }

        // Strict cross-chat guard: only auto-insert if THIS keyboard instance owns the dictation,
        // is still visible, is not in a password field, and is still focused on the exact same document!
        guard isKeyboardVisible,
              !documentState.isSecureField,
              let ownedID = activeOwnedDictationID,
              ownedID == finalDictationID,
              dictationStartDocumentID == textDocumentProxy.documentIdentifier else {
            bridgeClient.storeUninsertedFallbackText(rawText)
            return
        }

        let formatted = KeyboardTextFormatter.formatForInsertion(
            beforeCursor: textDocumentProxy.documentContextBeforeInput,
            text: rawText
        )
        insertDictatedText(formatted)
    }

    func insertSavedLastDictation() {
        guard !documentState.isSecureField else { return }
        let raw = bridgeClient.validLastSavedText
        guard !raw.isEmpty else { return }
        let formatted = KeyboardTextFormatter.formatForInsertion(
            beforeCursor: textDocumentProxy.documentContextBeforeInput,
            text: raw
        )
        insertDictatedText(formatted)
    }

    private func insertDictatedText(_ text: String) {
        guard !text.isEmpty else { return }
        lastInsertionGraceUntil = Date().addingTimeInterval(0.25)
        textDocumentProxy.insertText(text)
        lastInsertedText = text
        lastInsertedDocumentID = textDocumentProxy.documentIdentifier
        documentState.canUndoInsertion = true
    }

    func undoLastInsertion() {
        guard let inserted = lastInsertedText, !inserted.isEmpty,
              undoContextMatchesCurrentCursor() else {
            invalidateUndoState()
            return
        }
        for _ in 0..<inserted.count {
            textDocumentProxy.deleteBackward()
        }
        invalidateUndoState()
    }

    func insertSpace() {
        invalidateUndoState()
        textDocumentProxy.insertText(" ")
    }

    func insertReturn() {
        invalidateUndoState()
        textDocumentProxy.insertText("\n")
    }

    func deleteBackwardOnce() {
        invalidateUndoState()
        textDocumentProxy.deleteBackward()
    }

    func startBackspaceRepeat() {
        stopBackspaceRepeat()
        backspaceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(360))
            while !Task.isCancelled {
                guard let self, self.isKeyboardVisible else { break }
                self.deleteBackwardOnce()
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    func stopBackspaceRepeat() {
        backspaceTask?.cancel()
        backspaceTask = nil
    }
}

private struct VokelKeyboardRootView: View {
    @Bindable var client: KeyboardBridgeClient
    @Bindable var documentState: KeyboardDocumentState
    let controllerBox: WeakKeyboardControllerBox
    @Environment(\.openURL) private var openURL

    private var resolvedColorScheme: ColorScheme? {
        switch client.themeMode {
        case "light": return .light
        case "system": return nil
        default: return .dark
        }
    }

    private func triggerOpenHostApp() {
        documentState.openAppFailed = false
        guard let controller = controllerBox.controller,
              let url = controller.makeArmHostAppURL() else {
            documentState.openAppFailed = true
            return
        }
        let weakBox = controllerBox
        openURL(url) { accepted in
            if !accepted {
                Task { @MainActor in
                    weakBox.controller?.openHostAppFallback(url: url)
                }
            }
        }
    }

    var body: some View {
        VokelKeyboardView(
            client: client,
            documentState: documentState,
            onOpenHostAppToArm: { triggerOpenHostApp() },
            onNextKeyboard: { controllerBox.controller?.switchToNextKeyboard() },
            onInsertSavedLast: { controllerBox.controller?.insertSavedLastDictation() },
            onUndoInsertion: { controllerBox.controller?.undoLastInsertion() },
            onSpace: { controllerBox.controller?.insertSpace() },
            onBackspaceTap: { controllerBox.controller?.deleteBackwardOnce() },
            onBackspaceHoldStart: { controllerBox.controller?.startBackspaceRepeat() },
            onBackspaceHoldEnd: { controllerBox.controller?.stopBackspaceRepeat() },
            onReturn: { controllerBox.controller?.insertReturn() },
            onStartDictation: { controllerBox.controller?.startDictation(onNeedsArm: { triggerOpenHostApp() }) },
            onStopDictation: { controllerBox.controller?.stopDictation() },
            onCancelDictation: { controllerBox.controller?.cancelDictation() },
            onDisarm: { controllerBox.controller?.disarmSession() }
        )
        .tint(DesignTokens.Colors.accent)
        .preferredColorScheme(resolvedColorScheme)
    }
}
