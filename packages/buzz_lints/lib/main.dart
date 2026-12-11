import 'package:analysis_server_plugin/plugin.dart';
import 'package:analysis_server_plugin/registry.dart';

import 'src/max_file_lines.dart';
import 'src/no_stateful_widget.dart';

/// Entry point the analyzer loads for the `buzz_lints` plugin.
final plugin = _BuzzLintsPlugin();

class _BuzzLintsPlugin extends Plugin {
  @override
  String get name => 'buzz_lints';

  @override
  void register(PluginRegistry registry) {
    registry.registerWarningRule(MaxFileLines());
    registry.registerWarningRule(NoStatefulWidget());
  }
}
