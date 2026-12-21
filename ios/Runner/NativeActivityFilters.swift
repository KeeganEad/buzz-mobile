import Flutter
import UIKit

/// The navigation controller owns this table until the sheet is dismissed.
final class NativeActivityFilters: UITableViewController, UIAdaptivePresentationControllerDelegate {
  private var reply: FlutterResult?
  private var containerBackgroundColor: UIColor = .secondarySystemGroupedBackground
  private var initialSelection = [String]()
  private var selected = [String]()
  private var rows = [[[String: String]]]()

  static func register(messenger: FlutterBinaryMessenger, parent: UIViewController) -> FlutterMethodChannel {
    let channel = FlutterMethodChannel(name: "buzz/activity_filters", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak parent] call, result in
      guard call.method == "present" else { result(FlutterMethodNotImplemented); return }
      guard let parent, parent.viewIfLoaded?.window != nil, parent.presentedViewController == nil,
            let args = call.arguments as? [String: Any],
            let page = args["pageBackgroundArgb"] as? NSNumber,
            let container = args["containerBackgroundArgb"] as? NSNumber,
            let views = args["views"] as? [[String: String]], let view = args["view"] as? String,
            let types = args["types"] as? [[String: String]],
            let senders = args["senders"] as? [[String: String]],
            let type = args["type"] as? String, let sender = args["sender"] as? String else {
        result(FlutterError(code: "unavailable", message: "Cannot present filters", details: nil))
        return
      }
      let sheet = NativeActivityFilters(style: .insetGrouped)
      sheet.containerBackgroundColor = UIColor(argb: container.uint32Value)
      sheet.rows = [views, types, senders]
      sheet.selected = [view, type, sender]
      sheet.initialSelection = sheet.selected
      sheet.reply = result
      let nav = UINavigationController(rootViewController: sheet)
      nav.modalPresentationStyle = .formSheet
      nav.overrideUserInterfaceStyle = args["dark"] as? Bool == true ? .dark : .light
      nav.view.tintColor = .label
      // Keep the feed from showing through the smaller glass detent.
      let background = UIColor(argb: page.uint32Value)
      nav.view.backgroundColor = background
      sheet.tableView.backgroundColor = background
      if let sheet = nav.sheetPresentationController {
        let medium = UISheetPresentationController.Detent.Identifier("buzz.activity.medium")
        sheet.detents = [
          .custom(identifier: medium) { $0.maximumDetentValue * 0.67 },
          .large(),
        ]
        sheet.selectedDetentIdentifier = medium
        sheet.prefersGrabberVisible = true
      }
      NativeSheetRail.configurePlacement(nav, presenter: parent)
      nav.presentationController?.delegate = sheet
      parent.present(nav, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    return channel
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Activity filters"
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .close, target: self, action: #selector(close))
    let style: UIBarButtonItem.Style
    if #available(iOS 26.0, *) {
      style = .prominent
    } else {
      style = .done
    }
    let apply = UIBarButtonItem(
      image: UIImage(systemName: "checkmark"), style: style, target: self, action: #selector(applyFilters))
    apply.tintColor = .label
    apply.accessibilityLabel = "Apply filters"
    apply.isHidden = true
    navigationItem.rightBarButtonItem = apply
    NativeSheetRail.configureActions(navigationItem)
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 52
    NavigationTopEdge.configure(tableView, item: navigationItem)
  }

  private enum Section: Int { case sort, type, sender }

  private var sections: [Section] {
    ["drafts", "reminders"].contains(selected[1]) ? [.type] : [.sort, .type, .sender]
  }

  override func numberOfSections(in tableView: UITableView) -> Int {
    sections.count
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    switch sections[section] {
    case .sort: return "Sort by"
    case .type: return "What to show"
    case .sender: return "From"
    }
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    rows[sections[section].rawValue].count
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
    cell.backgroundColor = containerBackgroundColor
    var content = cell.defaultContentConfiguration()
    let section = sections[indexPath.section].rawValue
    let row = rows[section][indexPath.row]
    content.text = row["label"]
    content.image = row["icon"].flatMap { icon in
      if icon == "thread-spool" {
        return UIImage(named: icon)?.withRenderingMode(.alwaysTemplate)
      }
      return NativeTabler.image(icon, size: 22)
    }
    content.imageProperties.maximumSize = CGSize(width: 22, height: 22)
    content.imageProperties.tintColor = .label
    cell.contentConfiguration = content
    cell.tintColor = .label
    let checked = selected[section] == row["id"]
    cell.accessoryType = checked ? .checkmark : .none
    cell.accessibilityTraits = checked ? [.button, .selected] : .button
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    let section = sections[indexPath.section].rawValue
    guard let id = rows[section][indexPath.row]["id"] else { return }
    selected[section] = id
    navigationItem.rightBarButtonItem?.isHidden = selected == initialSelection
    tableView.reloadData()
  }

  @objc private func applyFilters() {
    dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { self.finish(apply: true) }
  }

  @objc private func close() {
    dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { self.finish() }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish()
  }

  private func finish(apply: Bool = false) {
    reply?(apply ? ["view": selected[0], "type": selected[1], "sender": selected[2]] : nil)
    reply = nil
  }
}
