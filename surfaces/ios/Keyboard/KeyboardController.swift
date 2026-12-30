import HumanwareShared
import UIKit

/// Only field edits touch the proxy. Capture text is composed separately, never copied from the host.
final class KeyboardController: UIInputViewController {
    private let stack = UIStackView()
    private var height: NSLayoutConstraint!
    private var expanded = false
    private var numbers = false
    private var shift = false
    private var note: String?
    private var notice: String?
    private var pending: KeyboardBridge.Request?
    private var document: UUID?
    private var monitor: Task<Void, Never>?
    private var undo: (UUID, String)?
    private var size = 0
    private var bridge: KeyboardBridge? { hasFullAccess ? .current : nil }
    private var barHeight: CGFloat { traitCollection.userInterfaceIdiom == .pad ? 48 : 44 }

    override func viewDidLoad() {
        super.viewDidLoad()
        hasDictationKey = true
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        height = view.heightAnchor.constraint(equalToConstant: barHeight)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([height, stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor)])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = Int(stack.bounds.width)
        if width > 0, width != size { size = width; render() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        reset()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let document, document != textDocumentProxy.documentIdentifier { reset(); render() }
    }

    private func reset() {
        if pending?.action == .dictate { cancel() }
        monitor?.cancel()
        pending = nil
        note = nil
        notice = nil
        document = nil
        undo = nil
        expanded = false
        numbers = false
        shift = false
    }

    private func row(_ height: CGFloat) -> UIStackView {
        let row = UIStackView()
        row.heightAnchor.constraint(equalToConstant: height).isActive = true
        stack.addArrangedSubview(row)
        return row
    }

    private func key(_ row: UIStackView, _ label: String, _ icon: String? = nil,
                     accent: Bool = false, action: @escaping (KeyboardController) -> Void) {
        let b = UIButton(type: .system)
        b.accessibilityLabel = label
        if let icon { b.setImage(UIImage(systemName: icon), for: .normal) }
        else { b.setTitle(label, for: .normal) }
        b.titleLabel?.font = .systemFont(ofSize: label.count == 1 ? 21 : 15)
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.tintColor = accent ? .systemBlue : .label
        b.setTitleColor(b.tintColor, for: .normal)
        if row.distribution == .fillEqually {
            var style = UIButton.Configuration.filled()
            style.baseBackgroundColor = .secondarySystemGroupedBackground
            style.baseForegroundColor = .label
            style.contentInsets = .zero
            style.cornerStyle = .medium
            b.configuration = style
        } else {
            b.widthAnchor.constraint(equalToConstant: max(32, min(48, CGFloat(size) / 8))).isActive = true
        }
        if icon == "globe" {
            b.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        } else {
            b.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                action(self)
                self.render()
            }, for: .touchUpInside)
        }
        row.addArrangedSubview(b)
    }

    private func line(_ row: UIStackView, _ text: String) {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.lineBreakMode = note == nil ? .byTruncatingTail : .byTruncatingHead
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
    }

    private func render() {
        for subview in stack.arrangedSubviews { subview.removeFromSuperview() }
        let bar = row(barHeight)
        if let note {
            key(bar, "Cancel", "xmark") { $0.note = nil; $0.expanded = false; $0.notice = nil }
            line(bar, notice ?? (note.isEmpty ? "Inbox note" : "Inbox: " + note))
            key(bar, "Save note to inbox", "checkmark.circle.fill", accent: true) { $0.save() }
        } else if let pending {
            key(bar, "Cancel", "xmark") { $0.cancel() }
            line(bar, notice ?? "Waiting…")
            if pending.action == .dictate, notice == "Listening…" {
                key(bar, "Stop and insert", "stop.circle.fill", accent: true) { $0.stop() }
            }
        } else if let notice {
            line(bar, notice)
            key(bar, "Dismiss", "xmark") { $0.notice = nil }
        } else {
            key(bar, "Photo to inbox", "camera") { $0.begin(.photo) }
            key(bar, "New inbox note", "square.and.pencil") {
                guard $0.bridge != nil else { $0.notice = "Enable Full Access for capture"; return }
                $0.note = ""; $0.expanded = true
            }
            key(bar, "Voice note to inbox", "waveform") { $0.begin(.voice) }
            key(bar, "Log meal", "fork.knife") { $0.begin(.meal) }
            bar.addArrangedSubview(UIView())
            if needsInputModeSwitchKey { key(bar, "Next keyboard", "globe") { _ in } }
            key(bar, expanded ? "Collapse" : "Type", expanded ? "chevron.down" : "keyboard") { $0.expanded.toggle() }
            if undo != nil {
                key(bar, "Undo dictation", "arrow.uturn.backward") { $0.undoInsertion() }
            } else {
                key(bar, "Delete", "delete.left") { $0.edit("⌫") }
            }
            key(bar, "Dictate into field", "mic.fill", accent: true) { $0.begin(.dictate) }
        }
        if expanded {
            let rows = numbers ? ["1234567890", "-/:;()$&@", ".,?!'#+=%"] : ["qwertyuiop","asdfghjkl","zxcvbnm"]
            for letters in rows {
                let r = row(42)
                r.distribution = .fillEqually
                r.spacing = 4
                for c in letters {
                    let s = shift ? c.uppercased() : String(c)
                    key(r, s) { $0.edit(s) }
                }
                _ = row(5)
            }
            let r = row(44)
            r.distribution = .fillEqually
            r.spacing = 3
            key(r, numbers ? "ABC" : "123") { $0.numbers.toggle() }
            key(r, "Shift", shift ? "shift.fill" : "shift") { $0.shift.toggle() }
            key(r, "space") { $0.edit(" ") }
            key(r, "Delete", "delete.left") { $0.edit("⌫") }
            key(r, "Return", "return") { $0.edit("\n") }
        }
        height.constant = barHeight + (expanded ? 185 : 0)
    }

    private func edit(_ s: String) {
        shift = false
        undo = nil
        if var value = note {
            if s == "⌫" { _ = value.popLast() } else { value += s }
            note = value
            notice = nil
        } else if s == "⌫" { textDocumentProxy.deleteBackward() }
        else { textDocumentProxy.insertText(s) }
    }

    private func save() {
        guard let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let bridge else { notice = "Full Access needed"; return }
        do {
            try bridge.saveNote(note)
            self.note = nil
            expanded = false
            notice = "Queued · open the app to deliver"
        } catch { notice = "Not saved · try again" }
    }

    private func begin(_ action: KeyboardBridge.Action) {
        guard let bridge else { notice = "Full Access needed for handoff"; return }
        let request = KeyboardBridge.Request(action)
        do { try bridge.begin(request) }
        catch { notice = "Handoff unavailable"; return }
        expanded = false
        document = textDocumentProxy.documentIdentifier
        pending = request
        notice = action == .dictate ? "Control Center → Dictate" : "Open the app to continue: " + action.rawValue
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.pending?.id == request.id else { return }
                self.poll(bridge, request)
            }
        }
    }

    private func cancel() {
        if let id = pending?.id {
            do { try bridge?.signal(id, cancel: true) }
            catch { notice = "Cancel failed · stop from Live Activity"; pending = nil; return }
        }
        pending = nil
        notice = nil
        monitor?.cancel()
    }

    private func stop() {
        guard let id = pending?.id else { return }
        do { try bridge?.signal(id, cancel: false); notice = "Transcribing…" }
        catch { notice = "Use Live Activity to stop" }
    }

    private func poll(_ bridge: KeyboardBridge, _ request: KeyboardBridge.Request) {
        let old = notice
        defer { if old != notice || pending == nil { render() } }
        guard document == textDocumentProxy.documentIdentifier, hasFullAccess,
              request.date.timeIntervalSinceNow > -120 else { cancel(); return }
        do {
            guard let result = try bridge.result(request.id) else {
                if !request.fresh(at: Date()) { cancel(); notice = "Handoff timed out" }
                return
            }
            switch result {
            case .listening: if notice != "Transcribing…" { notice = "Listening…" }
            case .processing: notice = "Transcribing…"
            case .failed(let message): pending = nil; notice = message
            case .text(let text):
                guard request.action == .dictate else { cancel(); return }
                pending = nil
                notice = nil
                undo = (textDocumentProxy.documentIdentifier, text)
                textDocumentProxy.insertText(text)
            }
            if pending == nil { try bridge.clear(request.id) }
        } catch { cancel(); notice = "Handoff failed" }
    }

    private func undoInsertion() {
        defer { undo = nil }
        guard let (id, text) = undo, id == textDocumentProxy.documentIdentifier,
              textDocumentProxy.selectedText == nil, textDocumentProxy.documentContextBeforeInput?.hasSuffix(text) == true else { return }
        for _ in text { textDocumentProxy.deleteBackward() }
    }
}
