import Flutter
import UIKit

// Both toolbar avatars leave a 4pt inset inside their 44pt glass controls.
private func toolbarAvatar(_ image: UIImage) -> UIImage {
  let size = CGSize(width: 36, height: 36)
  return UIGraphicsImageRenderer(size: size).image { _ in
    image.draw(in: CGRect(origin: .zero, size: size))
  }.withRenderingMode(.alwaysOriginal)
}

final class JumpToLatestGlassButtonFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    JumpToLatestGlassButtonPlatformView(
      frame: frame,
      viewIdentifier: viewId,
      arguments: args,
      messenger: messenger
    )
  }
}

private final class JumpToLatestGlassButton: UIButton {
  private static let hitTargetExpansion: CGFloat = 4

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds
      .insetBy(
        dx: -Self.hitTargetExpansion,
        dy: -Self.hitTargetExpansion
      )
      .contains(point)
  }
}

final class NavigationGlassButton: UIButton {
  var consumeOutsideTap = false
  private weak var menuBackdrop: UIControl?

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { menuBackdrop?.removeFromSuperview() }
  }

  private func installMenuBackdrop() {
    guard consumeOutsideTap, let host = window?.rootViewController?.view,
          let parent = host.superview else { return }
    menuBackdrop?.removeFromSuperview()
    // Place the touch target above Flutter's sheet and its modal barrier,
    // beneath the UIKit menu presentation.
    let backdrop = UIControl(frame: host.frame)
    backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    backdrop.accessibilityLabel = NSLocalizedString("Dismiss menu", comment: "")
    backdrop.accessibilityTraits = .button
    backdrop.addAction(UIAction { [weak self] _ in
      self?.contextMenuInteraction?.dismissMenu()
    }, for: .touchUpInside)
    parent.insertSubview(backdrop, aboveSubview: host)
    menuBackdrop = backdrop
  }

  var opensMenuAbove = false
  var hitTargetInsets = UIEdgeInsets.zero
  private static weak var visibleMenuButton: NavigationGlassButton?
  private var pendingMenuAction: (() -> Void)?
  private var menuVisible = false
  private var menuDismissing = false

  func afterMenuDismissal(_ action: @escaping () -> Void) {
    if menuVisible || menuDismissing {
      pendingMenuAction = action
    } else {
      DispatchQueue.main.async(execute: action)
    }
  }

  private func finishMenuDismissal() {
    if !menuVisible && Self.visibleMenuButton === self { Self.visibleMenuButton = nil }
    if !menuVisible { menuBackdrop?.removeFromSuperview() }
    menuDismissing = false
    let action = pendingMenuAction
    pendingMenuAction = nil
    action?()
  }
  var menuVisibilityChanged: ((Bool) -> Void)?
  var animateMenu: ((Bool, UIContextMenuInteractionAnimating?) -> Void)?
  weak var glassPreview: UIView?
  var onHighlightChanged: ((Bool) -> Void)?

  override func menuAttachmentPoint(for configuration: UIContextMenuConfiguration) -> CGPoint {
    guard opensMenuAbove else {
      return super.menuAttachmentPoint(for: configuration)
    }
    return CGPoint(x: bounds.midX, y: bounds.minY)
  }

  override var isHighlighted: Bool {
    didSet {
      if oldValue != isHighlighted { onHighlightChanged?(isHighlighted) }
    }
  }

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    willDisplayMenuFor configuration: UIContextMenuConfiguration,
    animator: UIContextMenuInteractionAnimating?
  ) {
    menuVisible = true
    pendingMenuAction = nil
    super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
    if let previous = Self.visibleMenuButton, previous !== self, previous.window === window {
      previous.contextMenuInteraction?.dismissMenu()
    }
    installMenuBackdrop()
    Self.visibleMenuButton = self
    animateMenu?(true, animator)
    menuVisibilityChanged?(true)
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    willEndFor configuration: UIContextMenuConfiguration,
    animator: UIContextMenuInteractionAnimating?
  ) {
    menuVisible = false
    menuDismissing = true
    super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
    animateMenu?(false, animator)
    menuVisibilityChanged?(false)
    // Flutter routes must start after UIKit removes the glass menu and its
    // source-button preview from the window's overlay hierarchy.
    if let animator {
      animator.addCompletion { [weak self] in self?.finishMenuDismissal() }
    } else {
      DispatchQueue.main.async { [weak self] in self?.finishMenuDismissal() }
    }
  }

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
  ) -> UITargetedPreview? {
    guard let glassPreview else {
      return super.contextMenuInteraction(interaction, previewForHighlightingMenuWithConfiguration: configuration)
    }
    return UITargetedPreview(view: glassPreview)
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    guard isEnabled, isUserInteractionEnabled, !isHidden, alpha > 0.01 else {
      return false
    }
    return bounds
      .inset(by: UIEdgeInsets(
        top: -hitTargetInsets.top,
        left: -hitTargetInsets.left,
        bottom: -hitTargetInsets.bottom,
        right: -hitTargetInsets.right
      ))
      .contains(point)
  }
}

final class JumpToLatestGlassButtonPlatformView: NSObject, FlutterPlatformView {
  private let containerView: UIView
  private let channel: FlutterMethodChannel
  private let button = JumpToLatestGlassButton(type: .system)

  init(
    frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?,
    messenger: FlutterBinaryMessenger
  ) {
    containerView = UIView(frame: frame)
    channel = FlutterMethodChannel(
      name: "buzz/jump_to_latest_glass/\(viewId)",
      binaryMessenger: messenger
    )
    super.init()

    containerView.backgroundColor = .clear
    containerView.isOpaque = false
    applyBrightness(from: args)

    var configuration: UIButton.Configuration
    if #available(iOS 26.0, *) {
      configuration = .glass()
    } else {
      configuration = .gray()
      configuration.baseBackgroundColor = UIColor.secondarySystemBackground
    }
    configuration.cornerStyle = .capsule
    configuration.baseForegroundColor = .label
    configuration.image = NativeTabler.image("arrow.down", size: 16)
    button.configuration = configuration
    button.accessibilityLabel = "Jump to latest message"
    button.translatesAutoresizingMaskIntoConstraints = false
    button.addAction(
      UIAction { [weak self] _ in
        self?.channel.invokeMethod("pressed", arguments: nil)
      },
      for: .touchUpInside
    )

    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setBrightness" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.applyBrightness(from: call.arguments)
      result(nil)
    }

    containerView.addSubview(button)
    NSLayoutConstraint.activate([
      button.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
      button.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
      button.widthAnchor.constraint(equalToConstant: 40),
      button.heightAnchor.constraint(equalToConstant: 40),
    ])
  }

  func view() -> UIView {
    containerView
  }

  private func applyBrightness(from value: Any?) {
    let brightness = (value as? [String: Any])?["brightness"] as? String
      ?? value as? String
    let interfaceStyle: UIUserInterfaceStyle = brightness == "dark" ? .dark : .light
    containerView.overrideUserInterfaceStyle = interfaceStyle
    button.overrideUserInterfaceStyle = interfaceStyle
    button.setNeedsUpdateConfiguration()
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }
}

final class NavigationGlassButtonFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    NavigationGlassButtonPlatformView(
      frame: frame,
      viewIdentifier: viewId,
      arguments: args,
      messenger: messenger
    )
  }
}

final class NavigationGlassButtonPlatformView: NSObject, FlutterPlatformView {
  private static let shutterIconRatio: CGFloat = 80.0 / 115.0
  private static let shutterInsetRatio: CGFloat = 20.0 / 115.0
  private let containerView: UIView
  private let channel: FlutterMethodChannel
  private let button = NavigationGlassButton(type: .system)
  private var navigationGlass: MergingNavigationGlass?
  private let activityIndicator = UIActivityIndicatorView(style: .medium)
  private let swatchView = UIView()
  private let composerGlyph = ComposerActionGlyph()
  private var labelForegroundColor: UIColor?
  private var showIconWithLabel = false
  private var labelFontSize: CGFloat?
  private var buttonLabel: String?
  private var buttonIconName = "chevron.backward"
  private var contentIcon = "back"
  private var buttonImage: UIImage?
  private var isBusy = false
  private var controlSize: CGFloat = 40
  private var isFilledBackground = false

  init(
    frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?,
    messenger: FlutterBinaryMessenger
  ) {
    containerView = UIView(frame: frame)
    channel = FlutterMethodChannel(
      name: "buzz/navigation_glass/\(viewId)",
      binaryMessenger: messenger
    )
    super.init()

    button.menuVisibilityChanged = { [weak self] visible in
      self?.channel.invokeMethod("menuVisibilityChanged", arguments: visible)
    }
    containerView.backgroundColor = .clear
    containerView.isOpaque = false
    let arguments = args as? [String: Any]
    button.consumeOutsideTap = arguments?["consumeOutsideTap"] as? Bool == true
    let buttonCenterX =
      (arguments?["buttonCenterX"] as? NSNumber)?.doubleValue ?? 24
    let hitTargetWidth =
      (arguments?["hitTargetWidth"] as? NSNumber)?.doubleValue ?? 48
    let hitTargetHeight =
      (arguments?["hitTargetHeight"] as? NSNumber)?.doubleValue ?? 48
    let controlWidth =
      (arguments?["controlWidth"] as? NSNumber)?.doubleValue ?? 40
    controlSize =
      (arguments?["controlSize"] as? NSNumber)?.doubleValue ?? 40
    let fillWidth = arguments?["fillWidth"] as? Bool ?? false

    var configuration: UIButton.Configuration
    if #available(iOS 26.0, *) {
      configuration = .glass()
    } else {
      configuration = .gray()
      configuration.baseBackgroundColor = UIColor.secondarySystemBackground
    }
    if arguments?["plain"] as? Bool == true || arguments?["mergingNavigation"] as? Bool == true { configuration = .plain() }
    configuration.cornerStyle = .capsule
    button.configuration = configuration
    button.onHighlightChanged = { [weak self] highlighted in
      self?.channel.invokeMethod("highlighted", arguments: highlighted)
    }
    applyContent(from: arguments)
    button.titleLabel?.numberOfLines = 1
    button.titleLabel?.lineBreakMode = .byClipping
    button.hitTargetInsets = UIEdgeInsets(
      top: max(0, (hitTargetHeight - controlSize) / 2),
      left: max(0, buttonCenterX - controlWidth / 2),
      bottom: max(0, (hitTargetHeight - controlSize) / 2),
      right: max(0, hitTargetWidth - buttonCenterX - controlWidth / 2)
    )
    containerView.accessibilityElementsHidden = arguments?["accessibilityHidden"] as? Bool ?? false
    button.accessibilityLabel = arguments?["accessibilityLabel"] as? String ?? "Back"
    button.translatesAutoresizingMaskIntoConstraints = false
    button.addAction(
      UIAction { [weak self] _ in
        self?.channel.invokeMethod("pressed", arguments: nil)
      },
      for: .touchUpInside
    )

    activityIndicator.translatesAutoresizingMaskIntoConstraints = false
    activityIndicator.hidesWhenStopped = true
    activityIndicator.isUserInteractionEnabled = false
    button.addSubview(activityIndicator)
    NSLayoutConstraint.activate([
      activityIndicator.centerXAnchor.constraint(equalTo: button.centerXAnchor),
      activityIndicator.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      activityIndicator.widthAnchor.constraint(equalToConstant: 24),
      activityIndicator.heightAnchor.constraint(equalToConstant: 24),
    ])

    swatchView.translatesAutoresizingMaskIntoConstraints = false
    swatchView.isUserInteractionEnabled = false
    swatchView.isHidden = true
    swatchView.layer.cornerCurve = .continuous
    button.addSubview(swatchView)
    let swatchSize = max(0, controlSize - 8)
    NSLayoutConstraint.activate([
      swatchView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
      swatchView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      swatchView.widthAnchor.constraint(equalToConstant: swatchSize),
      swatchView.heightAnchor.constraint(equalToConstant: swatchSize),
    ])
    swatchView.layer.cornerRadius = swatchSize / 2

    composerGlyph.translatesAutoresizingMaskIntoConstraints = false
    composerGlyph.isUserInteractionEnabled = false
    composerGlyph.isAccessibilityElement = false
    button.addSubview(composerGlyph)
    NSLayoutConstraint.activate([
      composerGlyph.centerXAnchor.constraint(equalTo: button.centerXAnchor),
      composerGlyph.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      composerGlyph.widthAnchor.constraint(equalToConstant: 24),
      composerGlyph.heightAnchor.constraint(equalToConstant: 24),
    ])
    applyAppearance(from: args)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "setArtworkPressed" {
        self?.button.isHighlighted = call.arguments as? Bool ?? false
        result(nil)
        return
      }
      if call.method == "setContent" {
        self?.setContent(from: call.arguments)
        result(nil)
        return
      }
      guard call.method == "setAppearance" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.applyAppearance(from: call.arguments)
      result(nil)
    }

    if arguments?["mergingNavigation"] as? Bool == true {
      let glass = MergingNavigationGlass(frame: containerView.bounds)
      glass.diameter = controlSize
      glass.vertical = arguments?["verticalNavigation"] as? Bool ?? false
      glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      containerView.addSubview(glass)
      navigationGlass = glass
      glass.centerSurface.contentView.addSubview(button)
      button.opensMenuAbove = !glass.vertical && arguments?["menuAbove"] as? Bool == true
      button.glassPreview = glass.centerSurface
      button.animateMenu = { [weak glass] visible, animator in
        glass?.setMenuOpen(visible, animator: animator)
      }
      NSLayoutConstraint.activate([
        button.leadingAnchor.constraint(equalTo: glass.centerSurface.contentView.leadingAnchor),
        button.trailingAnchor.constraint(equalTo: glass.centerSurface.contentView.trailingAnchor),
        button.topAnchor.constraint(equalTo: glass.centerSurface.contentView.topAnchor),
        button.bottomAnchor.constraint(equalTo: glass.centerSurface.contentView.bottomAnchor),
      ])
      return
    }
    containerView.addSubview(button)
    button.centerYAnchor.constraint(equalTo: containerView.centerYAnchor).isActive = true
    // A width-filling chip, or a control as tall as its hit target, sizes to
    // its container, so a kept-alive view follows Flutter's layout (such as a
    // text size change) instead of keeping the height it was created with.
    // It keeps its creation inset, which `hitTargetInsets` covers. Fixed-size
    // icons keep their size.
    if fillWidth || controlSize == hitTargetHeight {
      let tracking = button.heightAnchor.constraint(
        equalTo: containerView.heightAnchor,
        constant: controlSize - hitTargetHeight
      )
      // Optional, so a container laid out shorter than the inset can't
      // conflict with the non-negative height.
      tracking.priority = UILayoutPriority(999)
      NSLayoutConstraint.activate([
        tracking,
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 0),
      ])
    } else {
      button.heightAnchor.constraint(equalToConstant: controlSize).isActive = true
    }
    if fillWidth {
      button.centerXAnchor.constraint(equalTo: containerView.centerXAnchor).isActive = true
      button.widthAnchor.constraint(equalTo: containerView.widthAnchor).isActive = true
    } else {
      button.centerXAnchor.constraint(
        equalTo: containerView.leadingAnchor,
        constant: buttonCenterX
      ).isActive = true
      button.widthAnchor.constraint(equalToConstant: controlWidth).isActive = true
    }
  }

  /// The Tabler glyph for a Flutter `IosGlassNavigationIcon` name.
  static func iconName(for icon: String) -> String {
    switch icon {
    case "plus": return "plus"
    case "send": return "arrow.up"
    case "microphone": return "mic"
    case "close": return "xmark"
    case "check": return "checkmark"
    case "camera": return "camera"
    case "photoLibrary": return "photo.on.rectangle.angled"
    case "palette": return "paintpalette"
    case "droplet": return "drop.fill"
    case "emoji": return "face.smiling"
    case "person": return "person"
    case "frame": return "rectangle.stack"
    case "rotateCamera": return "arrow.triangle.2.circlepath.camera"
    case "shutter": return "circle.fill"
    case "sun": return "sun.max"
    case "moon": return "moon"
    case "trash": return "trash"
    case "bell": return "bell"
    case "search": return "magnifyingglass"
    case "filter": return "line.3.horizontal.decrease"
    case "compose": return "square.and.pencil"
    case "more", "moreCircle": return "ellipsis"
    case "chevronDown": return "chevron.down"
    case "reply": return "arrowshape.turn.up.left"
    case "systemAppearance": return "circle.lefthalf.filled"
    case "colorSwatch": return "circle.fill"
    default: return "chevron.backward"
    }
  }

  func view() -> UIView {
    containerView
  }

  /// Returns the pre-iOS-26 surface that maximizes contrast with the requested
  /// foreground while preserving the system surface when it already passes.
  static func fallbackBackgroundColor(
    foregroundColor: UIColor?,
    interfaceStyle: UIUserInterfaceStyle
  ) -> UIColor {
    let traits = UITraitCollection(userInterfaceStyle: interfaceStyle)
    let backgroundColor = UIColor.secondarySystemBackground.resolvedColor(with: traits)
    guard interfaceStyle != .dark, let foregroundColor else { return backgroundColor }
    let resolvedForeground = foregroundColor.resolvedColor(with: traits)
    if contrastRatio(foregroundColor: resolvedForeground, backgroundColor: backgroundColor) >= 3 {
      return backgroundColor
    }
    return .black
  }

  static func contrastRatio(
    foregroundColor: UIColor,
    backgroundColor: UIColor
  ) -> CGFloat {
    guard
      let foregroundLuminance = relativeLuminance(of: foregroundColor),
      let backgroundLuminance = relativeLuminance(of: backgroundColor)
    else { return 1 }
    let lighter = max(foregroundLuminance, backgroundLuminance)
    let darker = min(foregroundLuminance, backgroundLuminance)
    return (lighter + 0.05) / (darker + 0.05)
  }

  private static func relativeLuminance(of color: UIColor) -> CGFloat? {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var alpha: CGFloat = 0
    guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
      return nil
    }

    func linearize(_ component: CGFloat) -> CGFloat {
      component <= 0.04045
        ? component / 12.92
        : pow((component + 0.055) / 1.055, 2.4)
    }

    return 0.2126 * linearize(red) +
      0.7152 * linearize(green) +
      0.0722 * linearize(blue)
  }

  private func applyAppearance(from value: Any?) {
    let arguments = value as? [String: Any]
    let brightness = arguments?["brightness"] as? String
    let interfaceStyle: UIUserInterfaceStyle = brightness == "dark" ? .dark : .light
    let colorValue = (arguments?["foregroundColor"] as? NSNumber)?.uint32Value
    let foregroundColor = colorValue.map(Self.color(from:))
    let backgroundColor = (arguments?["backgroundColor"] as? NSNumber)
      .map { Self.color(from: $0.uint32Value) }
    if #available(iOS 26.0, *), arguments?.keys.contains("backgroundColor") == true {
      let filled = backgroundColor?.cgColor.alpha ?? 0 > 0
      // Replace the configuration only when the fill kind flips, and keep the
      // content styling applyContent installed; appearance-only updates
      // (selection, enabled, busy) must not reset it.
      if filled != isFilledBackground, let previous = button.configuration {
        var configuration = filled
          ? UIButton.Configuration.filled() : UIButton.Configuration.glass()
        configuration.cornerStyle = .capsule
        configuration.image = previous.image
        configuration.contentInsets = previous.contentInsets
        configuration.titleTextAttributesTransformer =
          previous.titleTextAttributesTransformer
        configuration.titleLineBreakMode = previous.titleLineBreakMode
        configuration.imagePadding = previous.imagePadding
        configuration.imagePlacement = previous.imagePlacement
        button.configuration = configuration
        isFilledBackground = filled
      }
      if filled {
        button.configuration?.baseBackgroundColor = backgroundColor
      }
    }
    let enabled = arguments?["enabled"] as? Bool ?? true
    let busy = arguments?["busy"] as? Bool ?? false
    let selected = arguments?["selected"] as? Bool ?? false
    let swatchColorValue = (arguments?["swatchColor"] as? NSNumber)?.uint32Value

    containerView.overrideUserInterfaceStyle = interfaceStyle
    button.overrideUserInterfaceStyle = interfaceStyle
    button.isEnabled = enabled
    button.isSelected = selected && (arguments?["tintsSelection"] as? Bool ?? true)
    // Resolve label contrast explicitly on the first selected frame as well as
    // later selections; UIKit may retain the initial glass title foreground.
    labelForegroundColor = button.isSelected
      ? (interfaceStyle == .dark ? .black : .white)
      : foregroundColor
    isBusy = busy
    if selected {
      button.accessibilityTraits.insert(.selected)
    } else {
      button.accessibilityTraits.remove(.selected)
    }
    button.configuration?.showsActivityIndicator = false
    if let foregroundColor {
      // Glass uses the view tint for its selected treatment. Keep it aligned
      // with the Buzz theme instead of falling back to the system blue tint.
      button.tintColor = foregroundColor
      button.configuration?.baseForegroundColor = foregroundColor
      activityIndicator.color = foregroundColor
    }
    if let swatchColorValue {
      swatchView.backgroundColor = Self.color(from: swatchColorValue)
    }
    if #unavailable(iOS 26.0) {
      button.configuration?.baseBackgroundColor = Self.fallbackBackgroundColor(
        foregroundColor: foregroundColor,
        interfaceStyle: interfaceStyle
      )
    }
    updateDisplayedContent()
    button.setNeedsUpdateConfiguration()
  }

  private func applyContent(from value: Any?, animateComposerGlyph: Bool = false) {
    let arguments = value as? [String: Any]
    let icon = arguments?["icon"] as? String
    contentIcon = icon ?? "back"
    buttonLabel = arguments?["label"] as? String
    labelFontSize = (arguments?["labelFontSize"] as? NSNumber).map { CGFloat(truncating: $0) }
    showIconWithLabel = arguments?["showIconWithLabel"] as? Bool == true
    button.configuration?.imagePadding = showIconWithLabel ? 8 : 0
    button.configuration?.imagePlacement = icon == "chevronDown" ? .trailing : .leading
    if let accessibilityLabel = arguments?["accessibilityLabel"] as? String {
      button.accessibilityLabel = accessibilityLabel
    }
    if let menu = arguments?["menu"] as? [[String: Any]] {
      // Keep creation actions and titled sections in reading order even above a bottom-bar trigger.
      let hasImages = menu.contains { !(($0["symbol"] as? String) ?? "").isEmpty }
      let hasOrderedActions = menu.contains { $0["sectionTitle"] is String || $0["destructive"] as? Bool == true }
      button.preferredMenuElementOrder = arguments?["fixedMenuOrder"] as? Bool == true || !hasImages || hasOrderedActions ? .fixed : .automatic
      var groups: [[UIMenuElement]] = [[]]
      var groupTitles = [""]
      for item in menu {
        if item["dividerBefore"] as? Bool == true || item["sectionTitle"] is String,
           !groups[groups.count - 1].isEmpty {
          groups.append([])
          groupTitles.append("")
        }
        if let title = item["sectionTitle"] as? String {
          groupTitles[groupTitles.count - 1] = title
        }
        let symbol = (hasImages ? item["symbol"] as? String : nil).flatMap {
          // A transparent image keeps the native menu's icon column aligned.
          $0.isEmpty
            ? UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in }
            : NativeTabler.image($0, size: 24)
        }
        var attributes: UIMenuElement.Attributes = []
        if item["enabled"] as? Bool != true { attributes.insert(.disabled) }
        if item["destructive"] as? Bool == true { attributes.insert(.destructive) }
        let action = UIAction(title: item["label"] as? String ?? "", image: symbol,
                        attributes: attributes,
                        state: item["checked"] as? Bool == true ? .on : .off) { [weak self] _ in
          let select = { [weak self] in
            self?.channel.invokeMethod("menuAction", arguments: item["id"])
          }
          if arguments?["deferMenuActions"] as? Bool == false {
            // Value changes do not navigate. Deliver them directly: UIKit may
            // begin dismissing the menu before invoking its selected UIAction.
            select()
          } else {
            self?.button.afterMenuDismissal { select() }
          }
        }
        groups[groups.count - 1].append(action)
      }
      button.menu = UIMenu(children: groups.enumerated().map { index, children in
        UIMenu(title: groupTitles[index], options: .displayInline, children: children)
      })
      button.showsMenuAsPrimaryAction = !menu.isEmpty
    }
    buttonIconName = Self.iconName(for: icon ?? "")
    if buttonLabel != nil {
      // A label's icon takes the requested size, as a pull-down's small
      // chevron does; it defaults to the icon-only size.
      buttonImage = showIconWithLabel
        ? NativeTabler.image(
          buttonIconName,
          size: (arguments?["iconSize"] as? NSNumber)?.doubleValue ?? 24
        )
        : nil
      button.configuration?.contentInsets = NSDirectionalEdgeInsets(
        top: 8,
        leading: 8,
        bottom: 8,
        trailing: 8
      )
      button.configuration?.titleLineBreakMode = .byClipping
      let labelWeight: UIFont.Weight = (arguments?["labelFontWeight"] as? Int) == 500 ? .medium : .semibold
      button.configuration?.titleTextAttributesTransformer =
        UIConfigurationTextAttributesTransformer { [weak self] incoming in
          var outgoing = incoming
          if let foreground = self?.labelForegroundColor {
            outgoing.foregroundColor = foreground
          }
          let preferred = UIFont.preferredFont(forTextStyle: .subheadline)
          outgoing.font = UIFont.systemFont(
            ofSize: self?.labelFontSize.map { UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: $0) } ?? preferred.pointSize,
            weight: labelWeight
          )
          return outgoing
        }
    } else {
      button.configuration?.titleTextAttributesTransformer = nil
      let iconInset: CGFloat = icon == "shutter"
        ? controlSize * Self.shutterInsetRatio
        : 8
      button.configuration?.contentInsets = NSDirectionalEdgeInsets(
        top: iconInset,
        leading: iconInset,
        bottom: iconInset,
        trailing: iconInset
      )
      let pointSize: CGFloat = icon == "shutter"
        ? controlSize * Self.shutterIconRatio
        : (arguments?["iconSize"] as? NSNumber)?.doubleValue ?? 24
      if icon == "shutter" {
        // The shutter is a solid disc, not Tabler's outlined circle glyph.
        buttonImage = UIGraphicsImageRenderer(size: CGSize(width: pointSize, height: pointSize)).image { _ in
          UIColor.white.setFill()
          UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: pointSize, height: pointSize)).fill()
        }.withRenderingMode(.alwaysTemplate)
      } else if icon == "moreCircle" {
        buttonImage = UIImage(systemName: "ellipsis.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize))
      } else {
        buttonImage = NativeTabler.image(buttonIconName, size: pointSize)
      }
    }
    if let bytes = arguments?["imageBytes"] as? FlutterStandardTypedData,
       let image = UIImage(data: bytes.data) {
      buttonImage = toolbarAvatar(image)
      button.configuration?.contentInsets = .zero
    }
    updateDisplayedContent(animateComposerGlyph: animateComposerGlyph)
    button.setNeedsUpdateConfiguration()
  }

  private func setContent(from value: Any?) {
    let arguments = value as? [String: Any]
    let nextIcon = arguments?["icon"] as? String ?? "back"
    let nextLabel = arguments?["label"] as? String
    guard nextIcon != contentIcon || nextLabel != buttonLabel else {
      applyContent(from: value)
      return
    }
    if Set([contentIcon, nextIcon]) == Set(["microphone", "send"]) {
      applyContent(from: value, animateComposerGlyph: true)
      return
    }
    let duration = UIAccessibility.isReduceMotionEnabled ? 0 : 0.12
    UIView.transition(
      with: button,
      duration: duration,
      options: [.transitionCrossDissolve, .beginFromCurrentState, .allowAnimatedContent],
      animations: { [weak self] in self?.applyContent(from: value) }
    )
  }

  private func updateDisplayedContent(animateComposerGlyph: Bool = false) {
    let usesComposerGlyph = contentIcon == "microphone" || contentIcon == "send"
    composerGlyph.isHidden = !usesComposerGlyph || isBusy
    if usesComposerGlyph {
      composerGlyph.setIcon(contentIcon, image: buttonImage,
        tint: labelForegroundColor ?? .label, animated: animateComposerGlyph)
    }
    if isBusy {
      button.configuration?.title = nil
      button.configuration?.image = nil
      swatchView.isHidden = true
      activityIndicator.startAnimating()
    } else {
      let displaysSwatch = contentIcon == "colorSwatch"
      button.configuration?.title = displaysSwatch ? nil : buttonLabel
      let image = button.isSelected
        ? buttonImage?.withTintColor(labelForegroundColor ?? .label, renderingMode: .alwaysOriginal)
        : buttonImage
      button.configuration?.image = usesComposerGlyph || displaysSwatch || (buttonLabel != nil && !showIconWithLabel) ? nil : image
      swatchView.isHidden = !displaysSwatch
      activityIndicator.stopAnimating()
    }
  }

  private static func color(from value: UInt32) -> UIColor {
    let alpha = CGFloat((value >> 24) & 0xFF) / 255
    let red = CGFloat((value >> 16) & 0xFF) / 255
    let green = CGFloat((value >> 8) & 0xFF) / 255
    let blue = CGFloat(value & 0xFF) / 255
    return UIColor(red: red, green: green, blue: blue, alpha: alpha)
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }
}

/// Three native glass elements share a compositor so their surfaces merge.
final class MergingNavigationGlass: UIView {
  var diameter: CGFloat = 56
  var vertical = false
  let leftSurface: UIVisualEffectView
  let centerSurface: UIVisualEffectView
  let rightSurface: UIVisualEffectView
  private let group: UIVisualEffectView
  private var movementAnimator: UIViewPropertyAnimator?

  override init(frame: CGRect) {
    if #available(iOS 26.0, *) {
      let container = UIGlassContainerEffect()
      container.spacing = 12
      group = UIVisualEffectView(effect: container)
      leftSurface = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
      centerSurface = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
      rightSurface = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    } else {
      group = UIVisualEffectView(effect: nil)
      leftSurface = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
      centerSurface = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
      rightSurface = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    }
    super.init(frame: frame)
    group.frame = bounds
    group.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(group)
    for surface in [leftSurface, rightSurface, centerSurface] {
      if #available(iOS 26.0, *) {
        surface.cornerConfiguration = .capsule()
      } else {
        surface.layer.cornerRadius = 28
        surface.clipsToBounds = true
      }
      group.contentView.addSubview(surface)
    }
    leftSurface.isUserInteractionEnabled = false
    rightSurface.isUserInteractionEnabled = false
  }

  required init?(coder: NSCoder) { nil }

  override func layoutSubviews() {
    super.layoutSubviews()
    // Use bounds/center rather than frame: side views may be transformed.
    leftSurface.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    rightSurface.bounds = leftSurface.bounds
    centerSurface.bounds = CGRect(x: 0, y: 0, width: vertical ? diameter : 112, height: diameter)
    leftSurface.center = vertical ? CGPoint(x: bounds.midX, y: diameter / 2) : CGPoint(x: diameter / 2, y: bounds.midY)
    rightSurface.center = vertical ? CGPoint(x: bounds.midX, y: bounds.height - diameter / 2) : CGPoint(x: bounds.width - diameter / 2, y: bounds.midY)
    centerSurface.center = CGPoint(x: bounds.midX, y: bounds.midY)
  }

  func setMenuOpen(_ open: Bool, animator: UIContextMenuInteractionAnimating?) {
    layoutIfNeeded()
    let movement = (vertical ? bounds.midY : bounds.midX) - diameter / 2
    let dx = vertical ? 0 : movement
    let dy = vertical ? movement : 0
    let changes = { [weak self] in
      guard let self else { return }
      self.leftSurface.transform = open
        ? CGAffineTransform(translationX: dx, y: dy).scaledBy(x: 0.9, y: 0.9) : .identity
      self.rightSurface.transform = open
        ? CGAffineTransform(translationX: -dx, y: -dy).scaledBy(x: 0.9, y: 0.9) : .identity
    }
    let opacity = { [weak self] in
      self?.leftSurface.alpha = open ? 0 : 1
      self?.rightSurface.alpha = open ? 0 : 1
    }
    // The live Flutter artwork uses this same 180 ms easeOutCubic curve.
    // UIKit's menu animator has different timing, which makes the glass outrun
    // its artwork. Start both from the visibility callback instead.
    if let movementAnimator, movementAnimator.state == .active {
      movementAnimator.stopAnimation(false)
      movementAnimator.finishAnimation(at: .current)
    }
    movementAnimator = nil
    if UIAccessibility.isReduceMotionEnabled {
      UIView.performWithoutAnimation {
        changes()
        opacity()
      }
    } else {
      let timing = UICubicTimingParameters(
        controlPoint1: CGPoint(x: 0.215, y: 0.61),
        controlPoint2: CGPoint(x: 0.355, y: 1)
      )
      let movement = UIViewPropertyAnimator(duration: 0.18, timingParameters: timing)
      movement.addAnimations(changes)
      movement.addAnimations(opacity, delayFactor: open ? 0.5 : 0)
      movementAnimator = movement
      movement.startAnimation()
    }
  }
}

/// Stable image views keep UIKit configuration updates out of the icon exchange.
private final class ComposerActionGlyph: UIView {
  private let microphone = UIImageView()
  private let send = UIImageView()
  private var icon: String?

  override init(frame: CGRect) {
    super.init(frame: frame)
    microphone.accessibilityIdentifier = "composer-microphone-glyph"
    send.accessibilityIdentifier = "composer-send-glyph"
    for view in [microphone, send] {
      view.contentMode = .center
      view.alpha = 0
      view.transform = CGAffineTransform(scaleX: 0.55, y: 0.55)
      addSubview(view)
    }
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func layoutSubviews() {
    super.layoutSubviews()
    for view in [microphone, send] {
      view.bounds = bounds
      view.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
  }

  func setIcon(_ next: String, image: UIImage?, tint: UIColor, animated: Bool) {
    let incoming = next == "send" ? send : microphone
    let outgoing = next == "send" ? microphone : send
    incoming.image = image
    incoming.tintColor = tint
    guard icon != next else { return }
    let hadIcon = icon != nil
    icon = next
    let changes = {
      incoming.alpha = 1
      incoming.transform = CGAffineTransform.identity
      outgoing.alpha = 0
      outgoing.transform = CGAffineTransform(scaleX: 0.55, y: 0.55)
    }
    if animated && hadIcon && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.22, delay: 0,
        usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
        options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
    } else {
      microphone.layer.removeAllAnimations()
      send.layer.removeAllAnimations()
      UIView.performWithoutAnimation(changes)
    }
  }
}

/// The glass capsule holding header controls side by side. The native bar's
/// grouped items and Flutter-hosted header groups both use it, so a joined
/// pair looks the same wherever it's drawn.
enum NavigationControlCapsule {
  static func make(
    controlSize: CGFloat,
    fallbackBackground: UIColor
  ) -> (surface: UIVisualEffectView, stack: UIStackView) {
    let surface = UIVisualEffectView()
    if #available(iOS 26.0, *) {
      let glass = UIGlassEffect(style: .regular)
      glass.isInteractive = true
      surface.effect = glass
      surface.cornerConfiguration = .capsule()
    } else {
      surface.backgroundColor = fallbackBackground
    }
    surface.layer.cornerRadius = controlSize / 2
    surface.layer.cornerCurve = .circular
    surface.clipsToBounds = true
    let stack = UIStackView()
    stack.axis = .horizontal
    stack.translatesAutoresizingMaskIntoConstraints = false
    surface.contentView.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
      stack.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
      stack.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor),
    ])
    return (surface, stack)
  }
}

final class NavigationGlassGroupFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    NavigationGlassGroupPlatformView(
      frame: frame,
      viewIdentifier: viewId,
      arguments: args,
      messenger: messenger
    )
  }
}

/// Flutter header icon controls joined in one glass capsule, each icon its
/// own full-size button. Reports a press with the icon's index.
final class NavigationGlassGroupPlatformView: NSObject, FlutterPlatformView {
  private let containerView: UIView
  private let channel: FlutterMethodChannel
  private let surface: UIVisualEffectView
  private var buttons: [UIButton] = []

  init(
    frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?,
    messenger: FlutterBinaryMessenger
  ) {
    let arguments = args as? [String: Any] ?? [:]
    let controlSize = (arguments["controlSize"] as? NSNumber)?.doubleValue ?? 44
    let iconSize = (arguments["iconSize"] as? NSNumber)?.doubleValue ?? 24
    containerView = UIView(frame: frame)
    containerView.backgroundColor = .clear
    containerView.isOpaque = false
    channel = FlutterMethodChannel(
      name: "buzz/navigation_glass_group/\(viewId)",
      binaryMessenger: messenger
    )
    let capsule = NavigationControlCapsule.make(
      controlSize: controlSize,
      fallbackBackground: .secondarySystemBackground
    )
    surface = capsule.surface
    super.init()

    surface.translatesAutoresizingMaskIntoConstraints = false
    containerView.addSubview(surface)
    NSLayoutConstraint.activate([
      surface.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
      surface.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
      surface.heightAnchor.constraint(equalToConstant: controlSize),
    ])
    let items = arguments["items"] as? [[String: Any]] ?? []
    for (index, item) in items.enumerated() {
      let button = UIButton(type: .system)
      let icon = NavigationGlassButtonPlatformView.iconName(for: item["icon"] as? String ?? "")
      button.setImage(NativeTabler.image(icon, size: iconSize), for: .normal)
      button.accessibilityLabel = item["label"] as? String
      if (arguments["profile"] as? [String: Any])?["index"] as? Int == index {
        button.showsMenuAsPrimaryAction = true
      } else {
        button.addAction(
          UIAction { [weak self] _ in
            self?.channel.invokeMethod("pressed", arguments: index)
          },
          for: .touchUpInside
        )
      }
      button.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: controlSize),
        button.heightAnchor.constraint(equalToConstant: controlSize),
      ])
      capsule.stack.addArrangedSubview(button)
      buttons.append(button)
    }
    applyAppearance(from: arguments)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setAppearance" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.applyAppearance(from: call.arguments)
      result(nil)
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }

  func view() -> UIView {
    containerView
  }

  private func applyAppearance(from value: Any?) {
    let arguments = value as? [String: Any] ?? [:]
    let style: UIUserInterfaceStyle =
      arguments["brightness"] as? String == "dark" ? .dark : .light
    containerView.overrideUserInterfaceStyle = style
    let foreground = (arguments["foregroundColor"] as? NSNumber).map { value -> UIColor in
      let argb = value.uint32Value
      return UIColor(
        red: CGFloat((argb >> 16) & 0xFF) / 255,
        green: CGFloat((argb >> 8) & 0xFF) / 255,
        blue: CGFloat(argb & 0xFF) / 255,
        alpha: CGFloat((argb >> 24) & 0xFF) / 255
      )
    }
    let enabled = arguments["enabled"] as? [Bool] ?? []
    for (index, button) in buttons.enumerated() {
      if let foreground { button.tintColor = foreground }
      button.isEnabled = index < enabled.count ? enabled[index] : true
    }
    if let profile = arguments["profile"] as? [String: Any],
       let index = profile["index"] as? Int, buttons.indices.contains(index) {
      let button = buttons[index]
      var avatar = UIImage(systemName: "person.crop.circle")
      if let bytes = profile["avatar"] as? FlutterStandardTypedData,
         let image = UIImage(data: bytes.data) {
        avatar = toolbarAvatar(image)
      }
      button.setImage(avatar, for: .normal)
      let openSettings: UIActionHandler = { [weak self] _ in
        self?.channel.invokeMethod("pressed", arguments: index)
      }
      let size = CGSize(width: 40, height: 40)
      let menuAvatar = UIGraphicsImageRenderer(size: size).image { renderer in
        renderer.cgContext.saveGState()
        avatarBadgePath(avatarSize: size.width, badgeCenter: 33, gapRadius: 10).addClip()
        avatar?.draw(in: CGRect(origin: .zero, size: size))
        renderer.cgContext.restoreGState()
        let rgb = (profile["color"] as? NSNumber)?.uint32Value ?? 0
        UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1).setFill()
        UIBezierPath(ovalIn: CGRect(x: 26.5, y: 26.5, width: 13, height: 13)).fill()
      }.withRenderingMode(.alwaysOriginal)
      let identity = UIAction(
        title: profile["name"] as? String ?? "Your profile",
        image: menuAvatar
      ) { [weak self] _ in
        self?.channel.invokeMethod("openPresence", arguments: nil)
      }
      identity.subtitle = profile["presence"] as? String
      var actions: [UIMenuElement] = [
        UIMenu(options: .displayInline, children: [identity]),
      ]
      if profile["appearance"] as? Bool == true {
        actions.append(UIAction(title: "Appearance", image: NativeTabler.image("circle.lefthalf.filled", size: 22)) {
          [weak self] _ in self?.channel.invokeMethod("appearance", arguments: nil)
        })
      }
      let settings = UIAction(
        title: "Settings", image: NativeTabler.image("gearshape", size: 22), handler: openSettings
      )
      button.menu = UIMenu(children: actions + [settings])
    }
    if #unavailable(iOS 26.0) {
      surface.backgroundColor = NavigationGlassButtonPlatformView.fallbackBackgroundColor(
        foregroundColor: foreground,
        interfaceStyle: style
      )
    }
  }
}
