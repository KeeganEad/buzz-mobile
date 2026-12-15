import Flutter
import UIKit

/// A hardware-key chord Dart handles, such as Command-B.
struct KeyChord {
  let key: String
  let flags: UIKeyModifierFlags

  init?(_ description: [String: Any]) {
    guard let key = description["key"] as? String else { return nil }
    self.key = key
    var flags: UIKeyModifierFlags = []
    if description["command"] as? Bool == true { flags.insert(.command) }
    if description["shift"] as? Bool == true { flags.insert(.shift) }
    if description["option"] as? Bool == true { flags.insert(.alternate) }
    if description["control"] as? Bool == true { flags.insert(.control) }
    self.flags = flags
  }
}

/// The text view behind a composer: a placeholder, chips drawn over hidden
/// source text, image paste, and hardware keys shared with Flutter.
final class ComposerTextView: UITextView {
  let placeholderLabel = UILabel()
  var onLayout: (() -> Void)?
  var onPasteImage: (() -> Void)?

  /// What a screen reader speaks for the text, with chips named and hidden
  /// source left out. Nil speaks the text itself.
  var spokenText: String?

  /// Keys Dart handles first; see `isClaimed`.
  var claimsKeys = false
  var chords: [KeyChord] = []

  private var wantsFocus = false
  private var lastBoundsHeight: CGFloat = 0
  private var chips: [(location: Int, spec: ChipSpec)] = []
  private var chipViews: [ChipView] = []
  private var heldKeys = Set<UIKeyboardHIDUsage>()
  private var enterAwaitingDart = false

  init() {
    super.init(frame: .zero, textContainer: nil)
    placeholderLabel.numberOfLines = 1
    placeholderLabel.isAccessibilityElement = false
    placeholderLabel.isUserInteractionEnabled = false
    addSubview(placeholderLabel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func updatePlaceholderVisibility() {
    placeholderLabel.isHidden = textStorage.length > 0
  }

  // MARK: Focus

  /// Focus asked for before the view is in a window takes effect once it is.
  func setFocused(_ focused: Bool) {
    wantsFocus = focused
    if focused {
      if window != nil { activate() }
    } else {
      resignFirstResponder()
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil && wantsFocus && !isFirstResponder { activate() }
  }

  /// Taking focus in the same layout pass that attaches the view leaves UIKit's
  /// text input session pointing at a view that is not yet on screen: the
  /// keyboard shows but keys are dropped. Waiting a turn avoids that.
  private func activate() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.wantsFocus, self.window != nil, !self.isFirstResponder else { return }
      self.becomeFirstResponder()
    }
  }

  // MARK: Layout and chips

  override func layoutSubviews() {
    super.layoutSubviews()
    let inset = textContainerInset
    placeholderLabel.frame = CGRect(
      x: inset.left, y: inset.top,
      width: max(0, bounds.width - inset.left - inset.right),
      height: placeholderLabel.sizeThatFits(
        CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
      ).height)
    pinContent()
    positionChips()
    onLayout?()
  }

  /// Keeps the text from ever scrolling past its last line, which leaves a
  /// blank area under it, and the caret in view when the view's height
  /// changes.
  private func pinContent() {
    let maxOffset = max(
      -adjustedContentInset.top,
      contentSize.height + adjustedContentInset.bottom - bounds.height)
    if contentOffset.y > maxOffset && !isTracking && !isDragging && !isDecelerating {
      contentOffset.y = maxOffset
    }
    if bounds.height != lastBoundsHeight {
      lastBoundsHeight = bounds.height
      scrollRangeToVisible(selectedRange)
    }
  }

  /// Draws the chips Dart's style runs ask for over the first character of
  /// each chip's source text.
  func setChips(_ next: [(location: Int, spec: ChipSpec)]) {
    chips = next
    while chipViews.count < chips.count {
      let view = ChipView()
      insertSubview(view, aboveSubview: placeholderLabel)
      chipViews.append(view)
    }
    for (index, view) in chipViews.enumerated() {
      if index < chips.count {
        if view.spec != chips[index].spec { view.spec = chips[index].spec }
      } else {
        view.isHidden = true
      }
    }
    positionChips()
  }

  func positionChips() {
    for (index, chip) in chips.enumerated() {
      let view = chipViews[index]
      guard
        chip.location + 1 <= textStorage.length,
        let start = position(from: beginningOfDocument, offset: chip.location),
        let end = position(from: start, offset: 1),
        let range = textRange(from: start, to: end)
      else {
        view.isHidden = true
        continue
      }
      let rect = firstRect(for: range)
      if rect.isNull || rect.isInfinite {
        view.isHidden = true
        continue
      }
      let size = chip.spec.size
      view.isHidden = false
      view.frame = CGRect(
        x: rect.minX + chip.spec.margin, y: rect.midY - size.height / 2,
        width: size.width, height: size.height
      ).integral
    }
  }

  // MARK: Paste

  /// Paste is offered for an image alone on the pasteboard, which a text view
  /// otherwise greys out.
  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages {
      return true
    }
    return super.canPerformAction(action, withSender: sender)
  }

  override func paste(_ sender: Any?) {
    if UIPasteboard.general.hasImages && !UIPasteboard.general.hasStrings {
      onPasteImage?()
      return
    }
    super.paste(sender)
  }

  // MARK: Accessibility

  override var accessibilityValue: String? {
    get { spokenText ?? super.accessibilityValue }
    set { super.accessibilityValue = newValue }
  }

  // MARK: Hardware keys

  /// Flutter sees every key press, so its own key state and shortcuts stay
  /// right. The ones Dart handles first (Enter and Tab alone, and the
  /// configured chords) are held back from the text view, which would insert
  /// a newline or a tab for them.
  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    flutterViewController?.pressesBegan(presses, with: event)
    var passed = Set<UIPress>()
    for press in presses {
      guard let key = press.key, isClaimed(key) else {
        passed.insert(press)
        continue
      }
      heldKeys.insert(key.keyCode)
      if key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keypadEnter {
        enterAwaitingDart = true
      }
    }
    if !passed.isEmpty { super.pressesBegan(passed, with: event) }
  }

  override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    flutterViewController?.pressesChanged(presses, with: event)
    let passed = presses.filter { !($0.key.map { heldKeys.contains($0.keyCode) } ?? false) }
    if !passed.isEmpty { super.pressesChanged(passed, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    flutterViewController?.pressesEnded(presses, with: event)
    releaseHeldKeys(presses, super.pressesEnded, event)
  }

  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    flutterViewController?.pressesCancelled(presses, with: event)
    releaseHeldKeys(presses, super.pressesCancelled, event)
  }

  private func releaseHeldKeys(
    _ presses: Set<UIPress>,
    _ pass: (Set<UIPress>, UIPressesEvent?) -> Void,
    _ event: UIPressesEvent?
  ) {
    var passed = Set<UIPress>()
    for press in presses {
      if let code = press.key?.keyCode, heldKeys.remove(code) != nil {
        if code == .keyboardReturnOrEnter || code == .keypadEnter { enterAwaitingDart = false }
      } else {
        passed.insert(press)
      }
    }
    if !passed.isEmpty { pass(passed, event) }
  }

  /// Dart reports an Enter it did not handle: insert what the system would.
  func insertHeldBackNewline() {
    guard enterAwaitingDart else { return }
    enterAwaitingDart = false
    insertText("\n")
  }

  private func isClaimed(_ key: UIKey) -> Bool {
    guard claimsKeys, markedTextRange == nil else { return false }
    let flags = key.modifierFlags.subtracting([.alphaShift, .numericPad])
    switch key.keyCode {
    case .keyboardReturnOrEnter, .keypadEnter, .keyboardTab:
      return flags.isEmpty
    default:
      let character = key.charactersIgnoringModifiers.lowercased()
      return chords.contains { $0.key == character && $0.flags == flags }
    }
  }

  private var flutterViewController: FlutterViewController? {
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? FlutterViewController { return controller }
      responder = current.next
    }
    return nil
  }
}
