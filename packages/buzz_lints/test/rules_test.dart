// The analyzer's own rule tests use this registry; analyzer_testing exposes
// no public alternative.
// ignore_for_file: implementation_imports
// test_reflective_loader finds tests by their test_ prefix.
// ignore_for_file: non_constant_identifier_names

import 'package:analyzer/src/lint/registry.dart';
import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:buzz_lints/src/max_file_lines.dart';
import 'package:buzz_lints/src/no_stateful_widget.dart';
import 'package:test/test.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(NoStatefulWidgetTest);
    defineReflectiveTests(MaxFileLinesTest);
  });

  test('lineCount matches wc -l and counts an unterminated last line', () {
    const cases = {'': 0, 'a': 1, 'a\n': 1, 'a\nb': 2, 'a\nb\n': 2, '\n': 1};
    for (final MapEntry(key: content, value: lines) in cases.entries) {
      expect(lineCount(content), lines, reason: content);
    }
  });
}

@reflectiveTest
class NoStatefulWidgetTest extends AnalysisRuleTest {
  @override
  String get analysisRule => 'no_stateful_widget';

  @override
  void setUp() {
    Registry.ruleRegistry.registerWarningRule(NoStatefulWidget());
    // The widget base classes' real hierarchy, each declared in the package
    // that declares the real one.
    newPackage('flutter').addFile('lib/widgets.dart', '''
abstract class Widget {
  const Widget({Object? key});
}
abstract class StatelessWidget extends Widget {
  const StatelessWidget({super.key});
}
abstract class StatefulWidget extends Widget {
  const StatefulWidget({super.key});
}
abstract class State<T extends StatefulWidget> {}
abstract class ImplicitlyAnimatedWidget extends StatefulWidget {
  const ImplicitlyAnimatedWidget({super.key});
}
mixin M {}
''');
    newPackage('flutter_riverpod').addFile('lib/flutter_riverpod.dart', '''
import 'package:flutter/widgets.dart';
abstract class ConsumerStatefulWidget extends StatefulWidget {
  const ConsumerStatefulWidget({super.key});
}
abstract class ConsumerWidget extends ConsumerStatefulWidget {
  const ConsumerWidget({super.key});
}
''');
    newPackage('hooks_riverpod').addFile('lib/hooks_riverpod.dart', '''
import 'package:flutter_riverpod/flutter_riverpod.dart';
export 'package:flutter_riverpod/flutter_riverpod.dart';
abstract class HookConsumerWidget extends ConsumerWidget {
  const HookConsumerWidget({super.key});
}
abstract class StatefulHookConsumerWidget extends ConsumerStatefulWidget {
  const StatefulHookConsumerWidget({super.key});
}
''');
    newPackage('flutter_hooks').addFile('lib/flutter_hooks.dart', '''
import 'package:flutter/widgets.dart';
abstract class HookWidget extends StatelessWidget {
  const HookWidget({super.key});
}
abstract class StatefulHookWidget extends StatefulWidget {
  const StatefulHookWidget({super.key});
}
''');
    // Packages must exist before the base setUp writes the package config.
    super.setUp();
  }

  Future<void> test_reportsStatefulBases() async {
    const imports = '''
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
''';
    const declarations = [
      'abstract class A extends StatefulWidget {}',
      'abstract class B extends ConsumerStatefulWidget {}',
      'abstract class C extends StatefulHookConsumerWidget {}',
      'abstract class D extends StatefulHookWidget {}',
      // A base declared in the same package doesn't hide the stateful one.
      'abstract class E extends A {}',
      // Nor does another Flutter base.
      'abstract class F extends ImplicitlyAnimatedWidget {}',
      // A named mixin application.
      'abstract class G = StatefulWidget with M;',
    ];
    final source = imports + declarations.join('\n');
    await assertDiagnostics(source, [
      for (final name in ['A', 'B', 'C', 'D', 'E', 'F', 'G'])
        lint(source.indexOf('class $name ') + 'class '.length, 1),
    ]);
  }

  Future<void> test_allowsStatelessRiverpodAndHooksWidgets() async {
    // ConsumerWidget and HookConsumerWidget extend ConsumerStatefulWidget.
    await assertNoDiagnostics('''
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
abstract class A extends ConsumerWidget {}
abstract class B extends HookConsumerWidget {}
abstract class C extends HookWidget {}
abstract class D extends StatelessWidget {}
abstract class E extends State<StatefulWidget> {}
abstract class F extends A {}
abstract class G = HookConsumerWidget with M;
''');
  }

  Future<void> test_ignoresFilesOutsideLib() async {
    final file = newFile('$testPackageRootPath/test/a_test.dart', '''
import 'package:flutter/widgets.dart';
abstract class A extends StatefulWidget {}
''');
    await assertNoDiagnosticsInFile(file.path);
  }
}

@reflectiveTest
class MaxFileLinesTest extends AnalysisRuleTest {
  @override
  String get analysisRule => 'max_file_lines';

  @override
  void setUp() {
    Registry.ruleRegistry.registerWarningRule(MaxFileLines());
    super.setUp();
  }

  Future<void> test_allowsTheLimit() async {
    await assertNoDiagnostics('// line\n' * MaxFileLines.maxLines);
  }

  Future<void> test_reportsOverTheLimit() async {
    await assertDiagnostics('// line\n' * (MaxFileLines.maxLines + 1), [
      lint(0, 0),
    ]);
  }

  Future<void> test_ignoresFilesOutsideLib() async {
    final file = newFile(
      '$testPackageRootPath/test/a_test.dart',
      '// line\n' * (MaxFileLines.maxLines + 1),
    );
    await assertNoDiagnosticsInFile(file.path);
  }
}
