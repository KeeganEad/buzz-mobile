import Flutter
import UIKit

@main
struct AddMembersIdentityTests {
  @MainActor static func main() {
    let keys = [String(repeating: "a", count: 64), String(repeating: "b", count: 64)]
    let labels = ["Scout · aaaaaaaa", "Scout · bbbbbbbb"]
    let users: [[String: Any]] = zip(keys, labels).map { key, label in
      ["pubkey": key, "name": label, "detail": "Same owner", "agent": true, "initial": "S", "avatarKey": key]
    }
    var selected: [String] = []
    var avatarReplies: [String: (Data?) -> Void] = [:]
    let avatar = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
    }.pngData()
    let picker = NativeAddMembersViewController(
      state: ["users": users, "selected": [], "query": "", "loading": false],
      loadAvatar: { key, _, reply in avatarReplies[key] = reply },
      send: { event, values in
        if event == "toggle", let key = values["pubkey"] as? String { selected.append(key) }
      }
    )
    picker.loadViewIfNeeded()
    for index in keys.indices {
      let path = IndexPath(row: index, section: 1)
      let cell = picker.tableView.dataSource!.tableView(picker.tableView, cellForRowAt: path)
      let content = cell.contentConfiguration as? UIListContentConfiguration
      precondition(content?.text == labels[index], "Visible identity must retain its qualifier")
      precondition(cell.isAccessibilityElement, "The row owns accessibility")
      precondition(cell.contentView.accessibilityElementsHidden, "No duplicate content stop")
      precondition(cell.accessibilityLabel == "\(labels[index]), Same owner", "VoiceOver must retain the qualifier")
      avatarReplies[keys[index]]?(avatar)
      precondition(cell.accessibilityLabel == "\(labels[index]), Same owner", "Avatar loading retains identity")
      precondition(cell.contentView.accessibilityElementsHidden, "Avatar loading keeps one accessibility owner")
      picker.tableView(picker.tableView, didSelectRowAt: path)
    }
    precondition(selected == keys, "Each distinct label must select its own pubkey")
    avatarReplies.removeAll()
    let renamed = [users[0].merging(["detail": "Renamed"]) { _, new in new }, users[1]]
    picker.update(["users": renamed, "selected": [], "query": "", "loading": false])
    let rebuilt = picker.tableView.dataSource!.tableView(picker.tableView, cellForRowAt: IndexPath(row: 0, section: 1))
    let rebuiltContent = rebuilt.contentConfiguration as? UIListContentConfiguration
    precondition(rebuiltContent?.secondaryText == "Renamed", "A changed row is redrawn")
    precondition(avatarReplies.isEmpty, "A loaded avatar is not fetched again on update")
    precondition(rebuiltContent?.image?.pngData() == UIImage(data: avatar!)?.pngData(), "A rebuilt row draws its loaded avatar at once")
    picker.update(["users": users, "selected": [users[1]], "query": "", "loading": false])
    let chosen = picker.tableView.dataSource!.tableView(picker.tableView, cellForRowAt: IndexPath(row: 0, section: 0))
    precondition(chosen.accessibilityLabel == "\(labels[1]), Same owner", "Selected identity retains its qualifier")
    precondition(chosen.accessibilityTraits.contains(.selected), "Selection is exposed to VoiceOver")
    // A result of the add (a request the membership authority will decide,
    // or a failure) shows above the list, where someone who picked from its
    // first rows is looking, and not in a footer below every result.
    picker.tableView.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
    let request = "Add requested. The membership authority will decide."
    let longList = (0..<40).map { index in
      ["pubkey": String(index), "name": "Person \(index)", "initial": "P", "avatarKey": String(index)] as [String: Any]
    }
    picker.update(["users": longList, "selected": [], "query": "", "loading": false, "notice": request])
    picker.tableView.layoutIfNeeded()
    precondition(picker.tableView.tableFooterView == nil, "The result is not a footer below the results")
    let header = picker.tableView.tableHeaderView
    let shown = header?.subviews.compactMap { $0 as? UILabel }.first
    precondition(shown?.text == request && picker.shownResult == request, "A notice shows above the list")
    precondition(header!.frame.width == 390 && header!.frame.height >= shown!.frame.height, "The notice is measured to the table")
    precondition(shown!.textColor != UIColor.systemRed, "A notice is not drawn as a failure")
    picker.update(["users": longList, "selected": [], "query": "", "loading": false, "notice": request, "submitting": false])
    precondition(picker.tableView.tableHeaderView === header, "A result already shown is not rebuilt or announced again")
    picker.update(["users": longList, "selected": [], "query": "", "loading": false, "error": "Try again", "notice": request])
    let failure = picker.tableView.tableHeaderView?.subviews.compactMap { $0 as? UILabel }.first
    precondition(failure?.text == "Try again", "A failure wins over a notice")
    picker.update(["users": longList, "selected": [], "query": "", "loading": false])
    precondition(picker.tableView.tableHeaderView == nil && picker.shownResult.isEmpty, "A new attempt clears the result")
    // Retrying after a failure that fails again with the same text: Flutter's
    // clear and the new failure can land in one update, so Add itself drops
    // the last result and the repeat is shown and announced as new.
    picker.update(["users": longList, "selected": [users[1]], "query": "", "loading": false, "error": "Try again"])
    let failed = picker.tableView.tableHeaderView
    precondition(failed != nil && picker.shownResult == "Try again", "A failure shows above the list")
    let addButton = picker.navigationItem.rightBarButtonItem!
    _ = addButton.target?.perform(addButton.action)
    precondition(picker.shownResult.isEmpty && picker.tableView.tableHeaderView == nil, "Add clears the last result")
    picker.update(["users": longList, "selected": [users[1]], "query": "", "loading": false, "error": "Try again", "submitting": false])
    let repeated = picker.tableView.tableHeaderView
    precondition(picker.shownResult == "Try again" && repeated != nil && repeated !== failed, "The same failure again is shown as new")
    print("Native member picker identity and accessibility passed")
  }
}
