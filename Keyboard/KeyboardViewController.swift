import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let bridgeClient = KeyboardBridgeClient()
    private var hostingController: UIHostingController<VokelKeyboardRootView>?
    private var lastInsertedCharCount: Int = 0
    private var backspaceRepeatTimer: Timer?
    private var isSecureFieldState = false
    private var returnKeyLabelState = KeyboardL10n.tr("kb.key.return")

    override func viewDidLoad() {
        super.viewDidLoad()

        bridgeClient.onInsertText = { [weak self] text in
            self?.insertDictatedText(text)
        }

        refreshDocumentTraits()

        let root = VokelKeyboardRootView(
            client: bridgeClient,
            stateProvider: self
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
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshDocumentTraits()
        bridgeClient.startMonitoring(hasFullAccess: hasFullAccess)
        updateRootView()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopBackspaceRepeat()
        bridgeClient.stopMonitoring()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        refreshDocumentTraits()
        updateRootView()
    }

    var isSecureField: Bool { isSecureFieldState }
    var returnKeyTitle: String { returnKeyLabelState }
    var canUndoInsertion: Bool { lastInsertedCharCount > 0 }
    var showsNextKeyboardButton: Bool { needsInputModeSwitchKey || true }

    private func refreshDocumentTraits() {
        isSecureFieldState = (textDocumentProxy.isSecureTextEntry == true)
        returnKeyLabelState = localizedReturnKeyLabel(for: textDocumentProxy.returnKeyType)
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

    private func updateRootView() {
        hostingController?.rootView = VokelKeyboardRootView(
            client: bridgeClient,
            stateProvider: self
        )
    }

    var armHostAppURL: URL? {
        let action = hasFullAccess ? "keyboard-arm" : "keyboard-setup"
        return URL(string: "vokel://\(action)")
    }

    func openHostAppFallback() {
        guard let url = armHostAppURL else { return }
        extensionContext?.open(url, completionHandler: nil)
    }

    func switchToNextKeyboard() {
        advanceToNextInputMode()
    }

    func startDictation(onNeedsArm: @escaping @MainActor () -> Void) {
        let beforeCursor = textDocumentProxy.documentContextBeforeInput
        Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await self.bridgeClient.startDictation(beforeCursor: beforeCursor)
            if !started && self.bridgeClient.connectionState == .cold {
                onNeedsArm()
            }
        }
    }

    func stopDictation() {
        Task { @MainActor [weak self] in
            await self?.bridgeClient.stopDictationAndInsert()
        }
    }

    func cancelDictation() {
        Task { @MainActor [weak self] in
            await self?.bridgeClient.cancelDictation()
        }
    }

    func disarmSession() {
        Task { @MainActor [weak self] in
            await self?.bridgeClient.disarmStandby()
        }
    }

    func insertSavedLastDictation() {
        let raw = bridgeClient.lastSavedText
        guard !raw.isEmpty else { return }
        let formatted = KeyboardTextFormatter.formatForInsertion(
            beforeCursor: textDocumentProxy.documentContextBeforeInput,
            text: raw
        )
        insertDictatedText(formatted)
    }

    private func insertDictatedText(_ text: String) {
        guard !text.isEmpty else { return }
        textDocumentProxy.insertText(text)
        lastInsertedCharCount = text.count
        updateRootView()
    }

    func undoLastInsertion() {
        guard lastInsertedCharCount > 0 else { return }
        for _ in 0..<lastInsertedCharCount {
            textDocumentProxy.deleteBackward()
        }
        lastInsertedCharCount = 0
        updateRootView()
    }

    func insertSpace() {
        lastInsertedCharCount = 0
        textDocumentProxy.insertText(" ")
        updateRootView()
    }

    func insertReturn() {
        lastInsertedCharCount = 0
        textDocumentProxy.insertText("\n")
        updateRootView()
    }

    func deleteBackwardOnce() {
        lastInsertedCharCount = max(0, lastInsertedCharCount - 1)
        textDocumentProxy.deleteBackward()
        updateRootView()
    }

    func startBackspaceRepeat() {
        stopBackspaceRepeat()
        backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.deleteBackwardOnce()
                    }
                }
            }
        }
    }

    func stopBackspaceRepeat() {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }
}

private struct VokelKeyboardRootView: View {
    @Bindable var client: KeyboardBridgeClient
    unowned let stateProvider: KeyboardViewController
    @Environment(\.openURL) private var openURL

    private func triggerOpenHostApp() {
        guard let url = stateProvider.armHostAppURL else { return }
        openURL(url) { accepted in
            if !accepted {
                stateProvider.openHostAppFallback()
            }
        }
    }

    var body: some View {
        VokelKeyboardView(
            client: client,
            isSecureField: stateProvider.isSecureField,
            returnKeyTitle: stateProvider.returnKeyTitle,
            canUndoInsertion: stateProvider.canUndoInsertion,
            hasNextKeyboardButton: stateProvider.showsNextKeyboardButton,
            onOpenHostAppToArm: { triggerOpenHostApp() },
            onNextKeyboard: { stateProvider.switchToNextKeyboard() },
            onInsertSavedLast: { stateProvider.insertSavedLastDictation() },
            onUndoInsertion: { stateProvider.undoLastInsertion() },
            onSpace: { stateProvider.insertSpace() },
            onBackspaceTap: { stateProvider.deleteBackwardOnce() },
            onBackspaceHoldStart: { stateProvider.startBackspaceRepeat() },
            onBackspaceHoldEnd: { stateProvider.stopBackspaceRepeat() },
            onReturn: { stateProvider.insertReturn() },
            onStartDictation: { stateProvider.startDictation(onNeedsArm: { triggerOpenHostApp() }) },
            onStopDictation: { stateProvider.stopDictation() },
            onCancelDictation: { stateProvider.cancelDictation() },
            onDisarm: { stateProvider.disarmSession() }
        )
        .tint(DesignTokens.Colors.accent)
        .preferredColorScheme(.dark)
    }
}
