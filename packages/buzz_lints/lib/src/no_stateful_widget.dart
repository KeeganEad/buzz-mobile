import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/error/error.dart';

/// Rejects widgets built on `StatefulWidget` or a stateful Riverpod or hooks
/// base, directly or through a base class declared in the same package.
///
/// It checks the nearest base class from another package rather than every
/// ancestor, because the allowed `ConsumerWidget` and `HookConsumerWidget`
/// are themselves implemented as stateful widgets.
class NoStatefulWidget extends AnalysisRule {
  NoStatefulWidget()
    : super(name: code.lowerCaseName, description: code.problemMessage);

  static const code = LintCode(
    'no_stateful_widget',
    '{0} is a stateful widget.',
    correctionMessage:
        'Use HookConsumerWidget or ConsumerWidget, with hooks for local state '
        'and Riverpod for shared state.',
    severity: DiagnosticSeverity.WARNING,
  );

  /// Stateful widget bases, keyed by the package that declares them.
  static const _statefulBases = {
    'flutter': {'StatefulWidget'},
    'flutter_riverpod': {'ConsumerStatefulWidget'},
    'hooks_riverpod': {'StatefulHookConsumerWidget'},
    'flutter_hooks': {'StatefulHookWidget'},
  };

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!context.isInLibDir) return;
    registry.addClassDeclaration(this, _Visitor(this));
  }

  static bool isStatefulWidget(InterfaceElement element) {
    final home = _packageOf(element);
    var type = element.supertype;
    while (type != null && _packageOf(type.element) == home) {
      type = type.superclass;
    }
    final base = type?.element;
    if (base == null) return false;
    return _statefulBases[_packageOf(base)]?.contains(base.name) ?? false;
  }

  /// The package an element is declared in, or null outside `package:` URIs.
  static String? _packageOf(Element element) {
    final uri = element.library?.uri;
    return uri != null && uri.isScheme('package')
        ? uri.pathSegments.first
        : null;
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final element = node.declaredFragment?.element;
    if (element != null && NoStatefulWidget.isStatefulWidget(element)) {
      final name = node.namePart.typeName;
      rule.reportAtToken(name, arguments: [name.lexeme]);
    }
  }
}
