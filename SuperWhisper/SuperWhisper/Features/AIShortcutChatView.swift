import AppKit
import SwiftUI

struct AIShortcutChatTurn: Identifiable {
    let id: UUID
    var role: String
    var text: String

    init(id: UUID = UUID(), role: String, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}

struct AIShortcutChatModelChoice: Identifiable, Equatable {
    let model: String
    let anthropic: Bool

    var id: String { "\(anthropic ? "anthropic" : "openai"):\(model)" }

    static var catalog: [AIShortcutChatModelChoice] {
        [false, true].flatMap { anthropic in
            AIActionClient.availableModels(anthropic: anthropic).map {
                AIShortcutChatModelChoice(model: $0, anthropic: anthropic)
            }
        }
    }
}

@MainActor
final class AIShortcutChatState: ObservableObject {
    @Published var turns: [AIShortcutChatTurn] = []
    @Published private(set) var partialResponse = ""
    @Published private(set) var regeneratingTurnID: UUID?
    private var streamID: UUID?
    private var bufferedText = ""
    private var flushTask: Task<Void, Never>?
    @Published var draft = ""
    @Published var hasSession = false
    @Published var isSending = false
    @Published var requestError: String?
    @Published var showsSettingsAction = false
    @Published var error: String?
    @Published var appliesOnSend = false
    @Published var canReplace = false
    @Published var canRetry = false
    @Published var canRegenerate = false
    @Published var selectableModels = AIShortcutChatModelChoice.catalog
    @Published var modelSummary = ""
    @Published var effortSummary = "padrão"
    @Published var replacementUnavailableReason = "Texto de página não editável. Use Copiar."
    var onSend: () -> Void = {}
    var onRetry: () -> Void = {}
    var onRegenerate: (AIShortcutChatModelChoice) -> Void = { _ in }
    var onCopy: () -> Void = {}
    var onReplace: () -> Void = {}
    var onClose: () -> Void = {}
    var onOpenSettings: () -> Void = {}

    /// Show the first delta immediately. Batch the rest so that Markdown and layout
    /// don't run once per token when the provider sends many tiny events.
    func beginStream(replacing turnID: UUID?) -> UUID {
        endStream()
        let id = UUID()
        streamID = id
        regeneratingTurnID = turnID
        return id
    }

    func receive(_ delta: String, for id: UUID) {
        guard streamID == id, !delta.isEmpty else { return }
        if partialResponse.isEmpty {
            partialResponse = delta
            return
        }
        bufferedText += delta
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled, let self, self.streamID == id else { return }
            self.partialResponse += self.bufferedText
            self.bufferedText = ""
            self.flushTask = nil
        }
    }

    func endStream(keepPartial: Bool = false) {
        flushTask?.cancel()
        flushTask = nil
        streamID = nil
        if keepPartial {
            partialResponse += bufferedText
        } else {
            partialResponse = ""
        }
        bufferedText = ""
        regeneratingTurnID = nil
    }

    var canSend: Bool {
        guard hasSession, !isSending, !canRetry else { return false }
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return appliesOnSend && partialResponse.isEmpty && turns.last?.role == "assistant"
    }
}

struct AIShortcutChatView: View {
    @ObservedObject var state: AIShortcutChatState

    @State private var followsLatestText = true

    private var hasResponse: Bool {
        !state.partialResponse.isEmpty || state.turns.contains { $0.role == "assistant" && !$0.text.isEmpty }
    }

    private func userMessage(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14))
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.modelSummary)
                        .font(.system(size: 13, weight: .semibold))
                    Text(state.effortSummary.isEmpty ? "padrão" : state.effortSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 12)
                .padding(.leading, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(ChatWindowDragHandle().accessibilityHidden(true))
                Button(action: state.onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .padding(.top, 4)
                .accessibilityLabel("Fechar chat")
                .help("Fechar (Esc)")
            }

            Divider().overlay(Color.white.opacity(0.08))

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(state.turns) { turn in
                            VStack(alignment: .leading, spacing: 6) {
                                if turn.id == state.turns.first?.id && turn.role == "user" {
                                    DisclosureGroup("Entrada inicial") {
                                        userMessage(turn.text)
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                } else if turn.role == "assistant" {
                                    Text("IA")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    if turn.id == state.regeneratingTurnID && !state.partialResponse.isEmpty {
                                        AIShortcutMarkdownView(source: state.partialResponse)
                                    } else {
                                        AIShortcutMarkdownView(source: turn.text)
                                    }
                                } else {
                                    Text("Você")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    userMessage(turn.text)
                                }
                            }
                            .id(turn.id)
                        }
                        if !state.partialResponse.isEmpty && state.regeneratingTurnID == nil {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(state.isSending ? "IA" : "Resposta parcial")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                AIShortcutMarkdownView(source: state.partialResponse)
                            }
                        }
                        if state.isSending && state.partialResponse.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Processando")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let requestError = state.requestError {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(requestError)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.red)
                                    .textSelection(.enabled)
                                if state.canRetry {
                                    Button("Tentar novamente", action: state.onRetry)
                                        .disabled(state.isSending)
                                }
                            }
                        }
                        if let error = state.error {
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundStyle(Color.red)
                                .textSelection(.enabled)
                        }
                        if state.showsSettingsAction {
                            Button("Abrir ajustes", action: state.onOpenSettings)
                        }
                        Color.clear.frame(height: 1).id("chat-bottom")
                    }
                    .padding(16)
                    .background(ChatScrollObserver { followsLatestText = $0 })
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
                .onChange(of: state.turns.count) { _, _ in
                    if followsLatestText { scrollProxy.scrollTo("chat-bottom", anchor: .bottom) }
                }
                .onChange(of: state.partialResponse.utf8.count) { _, _ in
                    if followsLatestText { scrollProxy.scrollTo("chat-bottom", anchor: .bottom) }
                }
                .onChange(of: state.isSending) { _, isSending in
                    if isSending { followsLatestText = true }
                    if followsLatestText { scrollProxy.scrollTo("chat-bottom", anchor: .bottom) }
                }
            }

            Divider().overlay(Color.white.opacity(0.08))

            VStack(spacing: 10) {
                AIShortcutChatInput(text: $state.draft, isSending: state.isSending, isEnabled: state.hasSession && !(state.appliesOnSend && state.isSending)) {
                    guard state.canSend else { return }
                    state.onSend()
                }
                .frame(minHeight: AIShortcutComposerMetrics.minimumHeight)
                .overlay(alignment: .topLeading) {
                    if state.draft.isEmpty {
                        Text("Pergunte sobre o resultado")
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.top, AIShortcutComposerMetrics.verticalInset)
                            .allowsHitTesting(false)
                    }
                }

                HStack(spacing: 12) {
                    Button("Copiar", action: state.onCopy)
                        .disabled(!hasResponse || state.isSending)
                    Button("Substituir", action: state.onReplace)
                        .disabled(!state.canReplace || !hasResponse || state.isSending)
                        .help(state.canReplace ? "Substituir o texto selecionado" : state.replacementUnavailableReason)
                    Menu("Gerar novamente") {
                        Section("OpenAI") {
                            regenerationOptions(anthropic: false)
                        }
                        Section("Anthropic") {
                            regenerationOptions(anthropic: true)
                        }
                    }
                    .fixedSize()
                    .disabled(!state.canRegenerate || state.isSending || state.turns.last?.role != "assistant")
                    .help("Escolha o modelo para gerar novamente a última resposta.")
                    Spacer(minLength: 0)
                    Button("Enviar", action: state.onSend)
                        .buttonStyle(.borderedProminent)
                        .disabled(!state.canSend)
                        .help(state.appliesOnSend ? "Enter aplica e copia. Shift+Enter insere uma nova linha." : "Return envia. Shift+Return insere uma nova linha.")
                }
                .controlSize(.small)
            }
            .padding(16)
        }
        .frame(minWidth: 460, minHeight: 420)
        .background(AIShortcutChatBlur())
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.14)))
        .preferredColorScheme(.dark)
    }

    private func regenerationOptions(anthropic: Bool) -> some View {
        ForEach(state.selectableModels.filter { $0.anthropic == anthropic }) { modelChoice in
            Button(modelChoice.model) {
                guard state.canRegenerate, !state.isSending, state.turns.last?.role == "assistant" else { return }
                state.onRegenerate(modelChoice)
            }
        }
    }
}

/// Only user-driven scrolling changes the follow preference. Growing content can
/// temporarily move the bottom out of view while SwiftUI lays out the next delta.
private struct ChatScrollObserver: NSViewRepresentable {
    let onScroll: (Bool) -> Void

    final class ObserverView: NSView {
        var onScroll: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSScrollView.didLiveScrollNotification, object: nil)
            if window != nil, let scroll = enclosingScrollView {
                NotificationCenter.default.addObserver(self, selector: #selector(didScroll(_:)),
                                                      name: NSScrollView.didLiveScrollNotification, object: scroll)
            }
        }

        @objc private func didScroll(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            onScroll?(gap < 32)
        }
    }

    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ view: ObserverView, context: Context) { view.onScroll = onScroll }
}

/// Only the header participates in window movement; message selection and controls
/// continue to receive their own mouse events.
private struct ChatWindowDragHandle: NSViewRepresentable {
    final class DragSurface: NSView {
        private var pointerOffset: NSPoint?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            pointerOffset = NSPoint(x: pointer.x - window.frame.minX, y: pointer.y - window.frame.minY)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let pointerOffset else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(NSPoint(x: pointer.x - pointerOffset.x, y: pointer.y - pointerOffset.y))
        }

        override func mouseUp(with event: NSEvent) { pointerOffset = nil }
    }

    func makeNSView(context: Context) -> DragSurface { DragSurface() }
    func updateNSView(_ nsView: DragSurface, context: Context) {}
}

private struct AIShortcutChatBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let visualEffectView = NSVisualEffectView()
        visualEffectView.material = .hudWindow
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .active
        return visualEffectView
    }

    func updateNSView(_ visualEffectView: NSVisualEffectView, context: Context) {}
}

private struct AIShortcutChatInput: NSViewRepresentable {
    @Binding var text: String
    var isSending: Bool
    var isEnabled: Bool
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = AIShortcutQuestionTextView()
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 0, height: AIShortcutComposerMetrics.verticalInset)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: AIShortcutComposerMetrics.minimumHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 460, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Pergunta para a IA")
        textView.onSubmit = onSubmit
        textView.isEditable = isEnabled
        textView.canTakeInitialFocus = isEnabled && !isSending
        scrollView.documentView = textView
        return scrollView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scrollView: NSScrollView, context: Context) -> CGSize? {
        let proposedWidth = AIShortcutComposerMetrics.layoutWidth(proposed: proposal.width, current: scrollView.bounds.width)
        let contentHeight = AIShortcutComposerMetrics.contentHeight(text: text, width: proposedWidth)
        scrollView.hasVerticalScroller = contentHeight > AIShortcutComposerMetrics.maximumHeight
        scrollView.documentView?.setFrameSize(NSSize(width: proposedWidth, height: contentHeight))
        return CGSize(width: proposedWidth, height: min(contentHeight, AIShortcutComposerMetrics.maximumHeight))
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? AIShortcutQuestionTextView else { return }
        if textView.string != text {
            textView.string = text
            if text.isEmpty {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        scrollView.invalidateIntrinsicContentSize()
        textView.onSubmit = onSubmit
        textView.isEditable = isEnabled
        textView.canTakeInitialFocus = isEnabled && !isSending
        textView.takeInitialFocusIfAvailable()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AIShortcutChatInput

        init(_ parent: AIShortcutChatInput) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

enum AIShortcutComposerMetrics {
    static let verticalInset: CGFloat = 4
    static let minimumHeight: CGFloat = 26
    static let maximumHeight: CGFloat = 148

    static func layoutWidth(proposed: CGFloat?, current: CGFloat) -> CGFloat {
        let naturalWidth = current.isFinite && current > 0 && current < CGFloat(Float.greatestFiniteMagnitude) ? current : 460
        guard let proposed, proposed.isFinite, proposed > 0, proposed < CGFloat(Float.greatestFiniteMagnitude) else {
            return naturalWidth
        }
        return proposed
    }

    static func contentHeight(text: String, width: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 14)
        let textStorage = NSTextStorage(string: text, attributes: [.font: font])
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: max(width, 11), height: CGFloat.greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 5
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        let laidOutHeight = max(layoutManager.usedRect(for: textContainer).maxY,
                                layoutManager.extraLineFragmentRect.maxY,
                                layoutManager.defaultLineHeight(for: font))
        return max(minimumHeight, ceil(laidOutHeight + 2 * verticalInset))
    }
}

private final class AIShortcutQuestionTextView: NSTextView {
    var onSubmit: () -> Void = {}
    var canTakeInitialFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        takeInitialFocusIfAvailable()
    }

    func takeInitialFocusIfAvailable() {
        guard canTakeInitialFocus, let window, window.isKeyWindow,
              window.firstResponder == nil || window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if AIShortcutResultPanel.isPlainReturn(keyCode: event.keyCode, flags: event.modifierFlags,
                                               composing: hasMarkedText()) {
            onSubmit()
            return
        }
        super.keyDown(with: event)
    }
}
