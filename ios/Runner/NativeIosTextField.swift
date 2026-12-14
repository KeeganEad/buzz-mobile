import CoreText
import Flutter
import UIKit

/// A multiline `UITextView` for Flutter, so typing, selection, the edit menu,
/// autocorrect, dictation and text replacement are the system's own.
///
/// Dart owns the value. This side reports edits as `value` events, focus
/// changes as `focus`, its content height as `height` and taps as `tap`, and
/// applies `setValue`, `setFocused` and `configure` calls from Dart without
/// echoing them back.
final class NativeIosTextFieldFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    _ = bundledFontsRegistered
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

/// Flutter bundles its fonts as assets that UIKit cannot see, so the font the
/// Dart text style names is registered with CoreText here.
private let bundledFontAssets = ["assets/fonts/InterVariable.ttf"]

private let bundledFontsRegistered: Void = {
  for asset in bundledFontAssets {
    let key = FlutterDartProject.lookupKey(forAsset: asset)
    guard let path = Bundle.main.path(forResource: key, ofType: nil) else {
      NSLog("NativeIosTextField: font asset \(asset) is missing from the bundle")
      continue
    }
    var error: Unmanaged<CFError>?
    if !CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: path) as CFURL, .process, &error) {
      let message = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown"
      NSLog("NativeIosTextField: could not register \(asset): \(message)")
    }
  }
}()

private final class NativeIosTextField: NSObject, FlutterPlatformView, UITextViewDelegate,
  UIGestureRecognizerDelegate
{
  private let textView = ComposerTextView()
  private let channel: FlutterMethodChannel
  private var lastSent: (text: String, location: Int, length: Int)?
  private var applyingFromDart = false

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
    textView.onLayout = { [weak self] in self?.reportHeight() }

    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    tap.cancelsTouchesInView = false
    tap.delegate = self
    textView.addGestureRecognizer(tap)

    configure(options)
    let text = options["text"] as? String ?? ""
    applyValue(
      text: text,
      start: options["start"] as? Int ?? text.utf16.count,
      end: options["end"] as? Int ?? text.utf16.count)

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
          end: arguments["end"] as? Int ?? 0)
        result(nil)
      case "setFocused":
        self.textView.setFocused(call.arguments as? Bool ?? false)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  func view() -> UIView { textView }

  // MARK: Dart to native

  private func configure(_ options: [String: Any]) {
    let size = CGFloat((options["fontSize"] as? NSNumber)?.doubleValue ?? 16)
    let lineHeight = CGFloat((options["lineHeight"] as? NSNumber)?.doubleValue ?? 21)
    let weight = (options["fontWeight"] as? NSNumber)?.intValue ?? 400
    let font = makeFont(family: options["fontFamily"] as? String, size: size, weight: weight)
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = lineHeight
    paragraph.maximumLineHeight = lineHeight
    let textColor = UIColor(argb: (options["textColor"] as? NSNumber)?.uint32Value ?? 0xFF00_0000)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: textColor,
      .paragraphStyle: paragraph,
      .kern: (options["letterSpacing"] as? NSNumber)?.doubleValue ?? 0,
      // UIKit puts the extra of a taller line above the text. Flutter splits
      // it evenly, so lift the baseline by half of what is missing below.
      .baselineOffset: (lineHeight - font.lineHeight) / 2,
    ]
    textView.textStorage.setAttributes(
      attributes, range: NSRange(location: 0, length: textView.textStorage.length))
    textView.typingAttributes = attributes
    textView.tintColor = UIColor(argb: (options["tintColor"] as? NSNumber)?.uint32Value ?? 0xFF00_7AFF)

    let dark = options["dark"] as? Bool ?? false
    textView.overrideUserInterfaceStyle = dark ? .dark : .light
    textView.keyboardAppearance = dark ? .dark : .light
    textView.isEditable = !(options["readOnly"] as? Bool ?? false)
    textView.textContainerInset = UIEdgeInsets(
      top: CGFloat((options["verticalInset"] as? NSNumber)?.doubleValue ?? 0),
      left: CGFloat((options["horizontalInset"] as? NSNumber)?.doubleValue ?? 0),
      bottom: CGFloat((options["verticalInset"] as? NSNumber)?.doubleValue ?? 0),
      right: CGFloat((options["horizontalInset"] as? NSNumber)?.doubleValue ?? 0))

    let placeholder = options["placeholder"] as? String ?? ""
    var placeholderAttributes = attributes
    placeholderAttributes[.foregroundColor] = UIColor(
      argb: (options["hintColor"] as? NSNumber)?.uint32Value ?? 0xFF8E_8E93)
    textView.placeholderLabel.attributedText = NSAttributedString(
      string: placeholder, attributes: placeholderAttributes)
    textView.accessibilityLabel = placeholder
    textView.setNeedsLayout()
  }

  private func makeFont(family: String?, size: CGFloat, weight: Int) -> UIFont {
    guard let family else {
      return .systemFont(ofSize: size, weight: Self.uiWeight(weight))
    }
    var attributes: [UIFontDescriptor.AttributeName: Any] = [.family: family]
    if weight != 400 {
      // 0x77676874 is the variable font weight axis, "wght".
      attributes[UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)] = [
        NSNumber(value: 0x7767_6874): NSNumber(value: weight)
      ]
    }
    let font = UIFont(descriptor: UIFontDescriptor(fontAttributes: attributes), size: size)
    if font.familyName != family {
      NSLog("NativeIosTextField: font family \(family) is not available, using \(font.familyName)")
    }
    return font
  }

  private static func uiWeight(_ weight: Int) -> UIFont.Weight {
    switch weight {
    case ..<150: return .ultraLight
    case ..<250: return .thin
    case ..<350: return .light
    case ..<450: return .regular
    case ..<550: return .medium
    case ..<650: return .semibold
    case ..<750: return .bold
    case ..<850: return .heavy
    default: return .black
    }
  }

  private func applyValue(text: String, start: Int, end: Int) {
    applyingFromDart = true
    defer { applyingFromDart = false }
    if textView.text != text {
      let attributes = textView.typingAttributes
      textView.attributedText = NSAttributedString(string: text, attributes: attributes)
      textView.typingAttributes = attributes
    }
    let length = text.utf16.count
    let location = min(max(0, min(start, end)), length)
    let range = NSRange(location: location, length: min(max(0, abs(end - start)), length - location))
    if textView.selectedRange != range { textView.selectedRange = range }
    lastSent = (text, range.location, range.length)
    textView.updatePlaceholderVisibility()
    reportHeight()
  }

  // MARK: Native to Dart

  private func emitValue() {
    guard !applyingFromDart else { return }
    let range = textView.selectedRange
    let current = (text: textView.text ?? "", location: range.location, length: range.length)
    if let lastSent, lastSent == current { return }
    lastSent = current
    channel.invokeMethod(
      "value",
      arguments: [
        "text": current.text,
        "start": current.location,
        "end": current.location + current.length,
      ])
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

  func textViewDidChange(_ textView: UITextView) {
    self.textView.updatePlaceholderVisibility()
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

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
  ) -> Bool { true }
}

private final class ComposerTextView: UITextView {
  let placeholderLabel = UILabel()
  var onLayout: (() -> Void)?
  private var wantsFocus = false
  private var lastBoundsHeight: CGFloat = 0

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

  override func layoutSubviews() {
    super.layoutSubviews()
    let inset = textContainerInset
    placeholderLabel.frame = CGRect(
      x: inset.left, y: inset.top,
      width: max(0, bounds.width - inset.left - inset.right),
      height: placeholderLabel.sizeThatFits(
        CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
      ).height)
    if bounds.height != lastBoundsHeight {
      lastBoundsHeight = bounds.height
      scrollRangeToVisible(selectedRange)
    }
    onLayout?()
  }
}

private extension UIColor {
  convenience init(argb: UInt32) {
    self.init(
      red: CGFloat((argb >> 16) & 0xFF) / 255,
      green: CGFloat((argb >> 8) & 0xFF) / 255,
      blue: CGFloat(argb & 0xFF) / 255,
      alpha: CGFloat((argb >> 24) & 0xFF) / 255)
  }
}

