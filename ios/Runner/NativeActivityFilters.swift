import Flutter
import UIKit

/// The navigation controller owns this table until the sheet is dismissed.
final class NativeActivityFilters: UITableViewController, UIAdaptivePresentationControllerDelegate {
  private var reply: FlutterResult?
  private var selected = [String]()
  private var rows = [[[String: String]]]()

  static func register(messenger: FlutterBinaryMessenger, parent: UIViewController) -> FlutterMethodChannel {
    let channel = FlutterMethodChannel(name: "buzz/activity_filters", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak parent] call, result in
      guard call.method == "present" else { result(FlutterMethodNotImplemented); return }
      guard let parent, parent.viewIfLoaded?.window != nil, parent.presentedViewController == nil,
            let args = call.arguments as? [String: Any],
            let types = args["types"] as? [[String: String]],
            let senders = args["senders"] as? [[String: String]],
            let type = args["type"] as? String, let sender = args["sender"] as? String else {
        result(FlutterError(code: "unavailable", message: "Cannot present filters", details: nil))
        return
      }
      let sheet = NativeActivityFilters(style: .insetGrouped)
      sheet.rows = [types, senders]
      sheet.selected = [type, sender]
      sheet.reply = result
      let nav = UINavigationController(rootViewController: sheet)
      nav.modalPresentationStyle = .formSheet
      nav.overrideUserInterfaceStyle = args["dark"] as? Bool == true ? .dark : .light
      nav.view.tintColor = .label
      nav.sheetPresentationController?.detents = [.large()]
      nav.presentationController?.delegate = sheet
      parent.present(nav, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    return channel
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Activity filters"
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .close, target: self, action: #selector(close))
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 52
    NavigationTopEdge.configure(tableView, item: navigationItem)
  }

  override func numberOfSections(in tableView: UITableView) -> Int {
    ["drafts", "reminders"].contains(selected[0]) ? 1 : 2
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    section == 0 ? "What to show" : "From"
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    rows[section].count
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let row = rows[indexPath.section][indexPath.row]
    let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
    var content = cell.defaultContentConfiguration()
    content.text = row["label"]
    content.image = row["icon"].flatMap { icon in
      if icon == "thread-spool" {
        return UIImage(named: icon)
      }
      return NativeTabler.image(icon, size: 22)
    }
    content.imageProperties.maximumSize = CGSize(width: 22, height: 22)
    content.imageProperties.tintColor = .label
    cell.contentConfiguration = content
    cell.tintColor = .label
    let checked = selected[indexPath.section] == row["id"]
    cell.accessoryType = checked ? .checkmark : .none
    cell.accessibilityTraits = checked ? [.button, .selected] : .button
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    guard let id = rows[indexPath.section][indexPath.row]["id"] else { return }
    selected[indexPath.section] = id
    tableView.reloadData()
  }

  @objc private func close() {
    dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { self.finish() }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish()
  }

  private func finish() {
    reply?(["type": selected[0], "sender": selected[1]])
    reply = nil
  }
}
