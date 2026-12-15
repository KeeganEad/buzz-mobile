import Flutter
import UIKit

/// A multiline `UITextView` for Flutter, so typing, selection, the edit menu,
/// autocorrect, dictation, undo and text replacement are the system's own.
///
/// Dart owns the value and its styling. This side reports edits as `value`
/// events (text, selection, the marked text range, and whether an Undo or
/// Redo made the change), focus changes as `focus`, its content height as
/// `height`, taps as `tap`, an image paste as `pasteImage` and a chosen custom
/// menu item as `menuAction`. It applies `setValue` (text, selection, style
/// runs and spoken text), `setFocused`, `configure` and `insertNewline` calls
/// from Dart without echoing them back.
final class NativeIosTextFieldFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    _ = BundledFonts.families
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier id: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    NativeIosTextField(
      frame: frame,
      id: id,
      messenger: messenger,
      options: args as? [String: Any] ?? [:]
    )
  }
}

private struct MenuItem {
  let id: String
  let title: String
  let children: [MenuItem]
  let requiresSelection: Bool
  let requiresText: Bool

  init(_ description: [String: Any]) {
    id = description["id"] as? String ?? ""
    title = description["title"] as? String ?? ""
    children = (description["children"] as? [[String: Any]] ?? []).map(MenuItem.init)
    requiresSelection = description["requiresSelection"] as? Bool ?? false
    requiresText = description["requiresText"] as? Bool ?? false
  }
}

private final class NativeIosTextField: NSObject, FlutterPlatformView, UITextViewDelegate,
  UIGestureRecognizerDelegate
{
  private let textView = ComposerTextView()
  private let channel: FlutterMethodChannel
  private var styling = TextStyling(options: [:])
  private var menu: [MenuItem] = []
  private var lastSent: SentValue?
  private var applyingFromDart = false
  private var appliedRuns: [[String: Any]] = []
  private var styleStale = false
  private var undoDirection = 0
  private var pendingEdit: NSRange?
  private var observers: [NSObjectProtocol] = []

  private struct SentValue: Equatable {
    var text: String
    var selection: NSRange
    var marked: NSRange?
  }

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, options: [String: Any]) {
    channel = FlutterMethodChannel(
      name: "buzz/native_ios_text_field/\(id)", binaryMessenger: messenger)
    super.init()
    textView.frame = frame
    textView.delegate = self
    textView.backgroundColor = .clear
    textView.isOpaque = false
    textView.textContainer.lineFragmentPadding = 0
    textView.contentInsetAdjustmentBehavior = .never
    textView.alwaysBounceVertical = false
    textView.keyboardDismissMode = .none
    textView.autocapitalizationType = .sentences
    textView.adjustsFontForContentSizeCategory = false
    textView.onLayout = { [weak self] in self?.reportHeight() }
    textView.onPasteImage = { [weak self] in self?.channel.invokeMethod("pasteImage", arguments: nil) }

    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    tap.cancelsTouchesInView = false
    tap.delegate = self
    textView.addGestureRecognizer(tap)

    observeUndo()
    configure(options)
    let text = options["text"] as? String ?? ""
    applyValue(
      text: text,
      start: options["start"] as? Int ?? text.utf16.count,
      end: options["end"] as? Int ?? text.utf16.count,
      runs: options["runs"] as? [[String: Any]] ?? [],
      spoken: options["spoken"] as? String)

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let arguments = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "configure":
        self.configure(arguments)
        result(nil)
      case "setValue":
        self.applyValue(
          text: arguments["text"] as? String ?? "",
          start: arguments["start"] as? Int ?? 0,
          end: arguments["end"] as? Int ?? 0,
          runs: arguments["runs"] as? [[String: Any]] ?? [],
          spoken: arguments["spoken"] as? String)
        result(nil)
      case "setFocused":
        self.textView.setFocused(call.arguments as? Bool ?? false)
        result(nil)
      case "insertNewline":
        self.textView.insertHeldBackNewline()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  func view() -> UIView { textView }

  // MARK: Dart to native

  private func configure(_ options: [String: Any]) {
    styling = TextStyling(options: options)
    let attributes = styling.baseAttributes
    textView.tintColor = UIColor(composerARGB: (options["tintColor"] as? NSNumber)?.uint32Value ?? 0xFF00_7AFF)

    let dark = options["dark"] as? Bool ?? false
    textView.overrideUserInterfaceStyle = dark ? .dark : .light
    textView.keyboardAppearance = dark ? .dark : .light
    textView.isEditable = !(options["readOnly"] as? Bool ?? false)
    let vertical = CGFloat((options["verticalInset"] as? NSNumber)?.doubleValue ?? 0)
    let horizontal = CGFloat((options["horizontalInset"] as? NSNumber)?.doubleValue ?? 0)
    textView.textContainerInset = UIEdgeInsets(
      top: vertical, left: horizontal, bottom: vertical, right: horizontal)

    let placeholder = options["placeholder"] as? String ?? ""
    var placeholderAttributes = attributes
    placeholderAttributes[.foregroundColor] = UIColor(
      composerARGB: (options["hintColor"] as? NSNumber)?.uint32Value ?? 0xFF8E_8E93)
    textView.placeholderLabel.attributedText = NSAttributedString(
      string: placeholder, attributes: placeholderAttributes)
    textView.accessibilityLabel = placeholder

    menu = (options["menu"] as? [[String: Any]] ?? []).map(MenuItem.init)
    textView.claimsKeys = options["claimsKeys"] as? Bool ?? false
    textView.chords = (options["chords"] as? [[String: Any]] ?? []).compactMap(KeyChord.init)

    // The base style decides every run, so a new one restyles the text.
    styleStale = true
    restyle(appliedRuns)
    textView.setNeedsLayout()
  }

  private func applyValue(
    text: String, start: Int, end: Int, runs: [[String: Any]], spoken: String?
  ) {
    applyingFromDart = true
    defer { applyingFromDart = false }
    textView.spokenText = spoken
    if textView.text != text { replaceText(with: text) }
    let length = text.utf16.count
    let location = min(max(0, min(start, end)), length)
    let range = NSRange(location: location, length: min(max(0, abs(end - start)), length - location))
    if textView.selectedRange != range { textView.selectedRange = range }
    restyle(runs)
    lastSent = SentValue(text: text, selection: range, marked: markedRange)
    textView.updatePlaceholderVisibility()
    reportHeight()
  }

  /// Swaps in Dart's text. A change inside the text goes through the text
  /// system, so Undo can take it back and the rest keeps its attributes; a
  /// replacement of everything (a sent draft, another draft) starts over.
  private func replaceText(with text: String) {
    let old = textView.text as NSString
    let new = text as NSString
    var prefix = 0
    let shortest = min(old.length, new.length)
    while prefix < shortest && old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
    var suffix = 0
    while suffix < shortest - prefix
      && old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix)
    {
      suffix += 1
    }
    let changed = NSRange(location: prefix, length: old.length - prefix - suffix)
    let replacement = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
    if prefix + suffix == 0 || new.length == 0 {
      textView.attributedText = NSAttributedString(string: text, attributes: styling.baseAttributes)
      textView.undoManager?.removeAllActions()
    } else if let start = textView.position(from: textView.beginningOfDocument, offset: changed.location),
      let end = textView.position(from: start, offset: changed.length),
      let range = textView.textRange(from: start, to: end)
    {
      textView.replace(range, withText: replacement)
    }
    styleStale = true
  }

  private var markedRange: NSRange? {
    guard let marked = textView.markedTextRange else { return nil }
    let start = textView.offset(from: textView.beginningOfDocument, to: marked.start)
    let end = textView.offset(from: textView.beginningOfDocument, to: marked.end)
    return NSRange(location: start, length: end - start)
  }

  /// Draws Dart's style runs. Composing text is left alone, as restyling it
  /// ends the composition; the runs are drawn once it commits.
  private func restyle(_ runs: [[String: Any]]) {
    appliedRuns = runs
    guard textView.markedTextRange == nil else {
      styleStale = true
      return
    }
    let storage = textView.textStorage
    let full = NSRange(location: 0, length: storage.length)
    var chips: [(location: Int, spec: ChipSpec)] = []
    storage.beginEditing()
    storage.setAttributes(styling.baseAttributes, range: full)
    for run in runs {
      guard let start = (run["start"] as? NSNumber)?.intValue,
        let end = (run["end"] as? NSNumber)?.intValue,
        start >= 0, start < end, end <= full.length
      else { continue }
      let (attributes, chip) = styling.attributes(forRun: run)
      storage.addAttributes(attributes, range: NSRange(location: start, length: end - start))
      if let chip { chips.append((start, chip)) }
    }
    storage.endEditing()
    textView.typingAttributes = styling.baseAttributes
    textView.setChips(chips)
    styleStale = false
  }

  // MARK: Native to Dart

  private func emitValue() {
    guard !applyingFromDart else { return }
    let current = SentValue(
      text: textView.text ?? "", selection: textView.selectedRange, marked: markedRange)
    if let lastSent, lastSent == current { return }
    lastSent = current
    var arguments: [String: Any] = [
      "text": current.text,
      "start": current.selection.location,
      "end": current.selection.location + current.selection.length,
      "history": undoDirection,
    ]
    if let marked = current.marked {
      arguments["composingStart"] = marked.location
      arguments["composingEnd"] = marked.location + marked.length
    }
    channel.invokeMethod("value", arguments: arguments)
  }

  /// Tells Dart which way an Undo or Redo is moving the text, so it can
  /// restore what it held with that text.
  private func observeUndo() {
    let center = NotificationCenter.default
    func watch(_ name: Notification.Name, _ direction: Int) {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          guard let self, note.object as AnyObject? === self.textView.undoManager else { return }
          self.undoDirection = direction
        })
    }
    watch(.NSUndoManagerWillUndoChange, -1)
    watch(.NSUndoManagerWillRedoChange, 1)
    watch(.NSUndoManagerDidUndoChange, 0)
    watch(.NSUndoManagerDidRedoChange, 0)
  }

  private var lastHeight: CGFloat = -1

  private func reportHeight() {
    let width = textView.bounds.width
    guard width > 0 else { return }
    let height = ceil(
      textView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height)
    guard abs(height - lastHeight) > 0.5 else { return }
    lastHeight = height
    channel.invokeMethod("height", arguments: ["height": height])
  }

  @objc private func tapped() { channel.invokeMethod("tap", arguments: nil) }

  func textView(
    _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
  ) -> Bool {
    pendingEdit = NSRange(location: range.location, length: text.utf16.count)
    return true
  }

  func textViewDidChange(_ textView: UITextView) {
    self.textView.updatePlaceholderVisibility()
    if textView.markedTextRange == nil {
      // Typed text takes the base style until Dart's runs arrive, instead of
      // the hidden style of the delimiter it follows.
      if let edit = pendingEdit, NSMaxRange(edit) <= textView.textStorage.length, edit.length > 0 {
        textView.textStorage.setAttributes(styling.baseAttributes, range: edit)
      }
      if styleStale { restyle(appliedRuns) }
    }
    pendingEdit = nil
    emitValue()
    reportHeight()
  }

  func textViewDidChangeSelection(_ textView: UITextView) { emitValue() }

  func textViewDidBeginEditing(_ textView: UITextView) {
    channel.invokeMethod("focus", arguments: ["focused": true])
  }

  func textViewDidEndEditing(_ textView: UITextView) {
    channel.invokeMethod("focus", arguments: ["focused": false])
  }

  // MARK: Edit menu

  func textView(
    _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
  ) -> UIMenu? {
    let custom = elements(for: menu, hasSelection: range.length > 0)
    return UIMenu(children: custom + suggestedActions)
  }

  private func elements(for items: [MenuItem], hasSelection: Bool) -> [UIMenuElement] {
    items.compactMap { item in
      if item.requiresSelection && !hasSelection { return nil }
      if item.requiresText && !UIPasteboard.general.hasStrings { return nil }
      if !item.children.isEmpty {
        return UIMenu(
          title: item.title, children: elements(for: item.children, hasSelection: hasSelection))
      }
      return UIAction(title: item.title) { [weak self] _ in
        self?.channel.invokeMethod("menuAction", arguments: ["id": item.id])
      }
    }
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
  ) -> Bool { true }
}
