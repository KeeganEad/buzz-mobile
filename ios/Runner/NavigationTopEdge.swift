import UIKit

/// Applies the app's soft navigation edge to app-owned native sheets.
/// OS-owned pickers retain their system presentation.
enum NavigationTopEdge {
  static func configure(_ scrollView: UIScrollView, item: UINavigationItem) {
    if #available(iOS 26.0, *) {
      scrollView.topEdgeEffect.style = .soft
      scrollView.bottomEdgeEffect.isHidden = true
    }
    let appearance = UINavigationBarAppearance()
    appearance.configureWithDefaultBackground()
    item.standardAppearance = appearance
    item.scrollEdgeAppearance = appearance
    item.compactAppearance = appearance
    item.compactScrollEdgeAppearance = appearance
  }
}

/// Let UIKit place the sheet and its navigation actions on the Duo cover.
@MainActor
enum NativeSheetRail {
  static func configurePlacement(_ navigation: UINavigationController, presenter: UIViewController) {
    #if canImport(UIKit, _version: 9127.0.85)
    guard #available(iOS 27.1, *) else { return }
    let insets = presenter.view.safeAreaInsets
    guard insets.top == 0, insets.left > 0 || insets.right > 0 else { return }
    navigation.sheetPresentationController?.preferredPlacement =
      presenter.view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .leading : .trailing
    #endif
  }

  static func configureActions(_ item: UINavigationItem) {
    #if canImport(UIKit, _version: 9127.0.85)
    if #available(iOS 27.1, *) {
      item.leftBarButtonItem?.axisBehavior = .verticalPreferred
      item.rightBarButtonItem?.axisBehavior = .verticalPreferred
    }
    #endif
  }
}
