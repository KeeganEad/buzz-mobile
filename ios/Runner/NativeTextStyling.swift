import CoreText
import Flutter
import UIKit

/// The fonts Dart text styles name, as UIKit can use them.
///
/// Flutter bundles its fonts as assets that UIKit cannot see, so each is
/// registered with CoreText here, and the family name the Dart style uses (the
/// pubspec alias) is mapped to the family name inside the font file.
enum BundledFonts {
  private static let assets = [
    "Inter": "assets/fonts/InterVariable.ttf",
    "GeistMono": "assets/fonts/GeistMono-Variable.ttf",
    "BuzzTabler": "assets/fonts/TablerIcons.ttf",
  ]

  /// Pubspec family alias to the font file's own family name.
  static let families: [String: String] = {
    var families: [String: String] = [:]
    for (alias, asset) in assets {
      let key = FlutterDartProject.lookupKey(forAsset: asset)
      guard let path = Bundle.main.path(forResource: key, ofType: nil) else {
        NSLog("NativeIosTextField: font asset \(asset) is missing from the bundle")
        continue
      }
      let url = URL(fileURLWithPath: path) as CFURL
      var error: Unmanaged<CFError>?
      if !CTFontManagerRegisterFontsForURL(url, .process, &error) {
        let message = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown"
        NSLog("NativeIosTextField: could not register \(asset): \(message)")
        continue
      }
      let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url) as? [CTFontDescriptor]
      guard
        let descriptor = descriptors?.first,
        let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute)
          as? String
      else {
        NSLog("NativeIosTextField: \(asset) has no family name")
        continue
      }
      families[alias] = family
    }
    return families
  }()
}

/// The base text style Dart sends in `configure`, and what a style run
/// changes from it.
struct TextStyling {
  var family: String?
  var size: CGFloat
  var weight: Int
  var lineHeight: CGFloat
  var letterSpacing: CGFloat
  var color: UIColor

  init(options: [String: Any]) {
    family = options["fontFamily"] as? String
    size = CGFloat((options["fontSize"] as? NSNumber)?.doubleValue ?? 16)
    weight = (options["fontWeight"] as? NSNumber)?.intValue ?? 400
    lineHeight = CGFloat((options["lineHeight"] as? NSNumber)?.doubleValue ?? 21)
    letterSpacing = CGFloat((options["letterSpacing"] as? NSNumber)?.doubleValue ?? 0)
    color = UIColor(composerARGB: (options["textColor"] as? NSNumber)?.uint32Value ?? 0xFF00_0000)
  }

  func font(family: String?, size: CGFloat, weight: Int) -> UIFont {
    guard let family else {
      return .systemFont(ofSize: size, weight: Self.uiWeight(weight))
    }
    let fileFamily = BundledFonts.families[family] ?? family
    var attributes: [UIFontDescriptor.AttributeName: Any] = [.family: fileFamily]
    if weight != 400 {
      // 0x77676874 is the variable font weight axis, "wght".
      attributes[UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)] = [
        NSNumber(value: 0x7767_6874): NSNumber(value: weight)
      ]
    }
    let font = UIFont(descriptor: UIFontDescriptor(fontAttributes: attributes), size: size)
    if font.familyName != fileFamily {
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

  var paragraph: NSParagraphStyle {
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = lineHeight
    paragraph.maximumLineHeight = lineHeight
    return paragraph
  }

  var baseAttributes: [NSAttributedString.Key: Any] {
    attributes(font: font(family: family, size: size, weight: weight), color: color)
  }

  private func attributes(font: UIFont, color: UIColor) -> [NSAttributedString.Key: Any] {
    [
      .font: font,
      .foregroundColor: color,
      .paragraphStyle: paragraph,
      .kern: letterSpacing,
      // UIKit puts the extra of a taller line above the text. Flutter splits
      // it evenly, so lift the baseline by half of what is missing below. The
      // hidden source of a chip or delimiter is too small to matter.
      .baselineOffset: font.pointSize < 1 ? 0 : (lineHeight - font.lineHeight) / 2,
    ]
  }

  /// The attributes a run changes from the base style, and the chip it draws
  /// over its first character.
  func attributes(forRun run: [String: Any]) -> (
    attributes: [NSAttributedString.Key: Any], chip: ChipSpec?
  ) {
    var result: [NSAttributedString.Key: Any] = [:]
    func number(_ key: String) -> NSNumber? { run[key] as? NSNumber }

    let changesFont =
      run["family"] != nil || number("size") != nil || number("weight") != nil
    if changesFont {
      let font = font(
        family: (run["family"] as? String) ?? family,
        size: CGFloat(number("size")?.doubleValue ?? Double(size)),
        weight: number("weight")?.intValue ?? weight)
      let overrides = attributes(font: font, color: color)
      result[.font] = font
      result[.baselineOffset] = overrides[.baselineOffset]
    }
    if let argb = number("color") { result[.foregroundColor] = UIColor(composerARGB: argb.uint32Value) }
    if let argb = number("background") {
      result[.backgroundColor] = UIColor(composerARGB: argb.uint32Value)
    }
    if run["underline"] as? Bool == true { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
    if run["strike"] as? Bool == true { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
    if let spacing = number("spacing") { result[.kern] = CGFloat(spacing.doubleValue) }
    if run["italic"] as? Bool == true {
      // TextKit 2 ignores `.obliqueness`, so skew the font itself, as Skia does
      // for a font without an italic face (a quarter of the height).
      let upright = (result[.font] as? UIFont) ?? (baseAttributes[.font] as! UIFont)
      let skew = CGAffineTransform(a: 1, b: 0, c: 0.25, d: 1, tx: 0, ty: 0)
      result[.font] = UIFont(
        descriptor: upright.fontDescriptor.withMatrix(skew), size: upright.pointSize)
    }

    var chip: ChipSpec?
    if let description = run["chip"] as? [String: Any] {
      let spec = ChipSpec(description: description, styling: self)
      chip = spec
      // The chip draws over its first character: make that one take the
      // chip's width and draw nothing, as the hidden source after it does.
      let tiny = font(family: family, size: 0.01, weight: weight)
      result[.font] = tiny
      result[.baselineOffset] = 0
      result[.foregroundColor] = UIColor.clear
      result[.backgroundColor] = nil
      result[.kern] = spec.advance
    }
    return (result, chip)
  }
}

/// One chip a native text view draws in place of the source characters of a
/// mention or link.
struct ChipSpec: Equatable {
  let label: String
  let ink: UIColor
  let fill: UIColor
  let border: UIColor?
  let radius: CGFloat
  let labelFont: UIFont
  let iconFont: UIFont?
  let icon: String?
  let margin: CGFloat

  private static let leading: CGFloat = 5
  private static let trailing: CGFloat = 6
  private static let iconGap: CGFloat = 3
  private static let verticalPadding: CGFloat = 2

  init(description: [String: Any], styling: TextStyling) {
    func number(_ key: String) -> NSNumber? { description[key] as? NSNumber }
    label = description["label"] as? String ?? ""
    ink = UIColor(composerARGB: number("ink")?.uint32Value ?? 0xFF00_0000)
    fill = UIColor(composerARGB: number("fill")?.uint32Value ?? 0)
    border = number("border").map { UIColor(composerARGB: $0.uint32Value) }
    radius = CGFloat(number("radius")?.doubleValue ?? 6)
    let size = CGFloat(number("size")?.doubleValue ?? Double(styling.size))
    labelFont = styling.font(
      family: styling.family, size: size, weight: number("weight")?.intValue ?? 500)
    if let codePoint = number("icon")?.uint32Value, let scalar = Unicode.Scalar(codePoint) {
      icon = String(Character(scalar))
      iconFont = styling.font(
        family: description["iconFont"] as? String, size: size * 0.95, weight: 400)
    } else {
      icon = nil
      iconFont = nil
    }
    margin = size / 17
  }

  static func == (lhs: ChipSpec, rhs: ChipSpec) -> Bool {
    lhs.label == rhs.label && lhs.ink == rhs.ink && lhs.fill == rhs.fill
      && lhs.border == rhs.border && lhs.radius == rhs.radius && lhs.labelFont == rhs.labelFont
      && lhs.icon == rhs.icon && lhs.iconFont == rhs.iconFont
  }

  private var iconWidth: CGFloat {
    guard let icon, let iconFont else { return 0 }
    return ceil((icon as NSString).size(withAttributes: [.font: iconFont]).width) + Self.iconGap
  }

  private var labelWidth: CGFloat {
    ceil((label as NSString).size(withAttributes: [.font: labelFont]).width)
  }

  /// The chip's own size.
  var size: CGSize {
    CGSize(
      width: Self.leading + iconWidth + labelWidth + Self.trailing,
      height: ceil(labelFont.pointSize) + 2 * Self.verticalPadding)
  }

  /// How far the chip advances the text: its width and a margin each side.
  var advance: CGFloat { size.width + 2 * margin }

  func draw(in bounds: CGRect) {
    let path = UIBezierPath(
      roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: min(radius, bounds.height / 2))
    fill.setFill()
    path.fill()
    if let border {
      border.setStroke()
      path.lineWidth = 1
      path.stroke()
    }
    var x = Self.leading
    if let icon, let iconFont {
      let iconSize = (icon as NSString).size(withAttributes: [.font: iconFont])
      (icon as NSString).draw(
        at: CGPoint(x: x, y: (bounds.height - iconSize.height) / 2),
        withAttributes: [.font: iconFont, .foregroundColor: ink])
      x += iconWidth
    }
    let labelSize = (label as NSString).size(withAttributes: [.font: labelFont])
    (label as NSString).draw(
      at: CGPoint(x: x, y: (bounds.height - labelSize.height) / 2),
      withAttributes: [.font: labelFont, .foregroundColor: ink])
  }
}

/// Draws one [ChipSpec] over the text view, without taking touches.
final class ChipView: UIView {
  var spec: ChipSpec? { didSet { setNeedsDisplay() } }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    contentMode = .redraw
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func draw(_ rect: CGRect) { spec?.draw(in: bounds) }
}

extension UIColor {
  convenience init(composerARGB argb: UInt32) {
    self.init(
      red: CGFloat((argb >> 16) & 0xFF) / 255,
      green: CGFloat((argb >> 8) & 0xFF) / 255,
      blue: CGFloat(argb & 0xFF) / 255,
      alpha: CGFloat((argb >> 24) & 0xFF) / 255)
  }
}
