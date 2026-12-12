import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/error/error.dart';

/// Rejects any subclass of Flutter's `StatefulWidget`, such as
/// `ConsumerStatefulWidget` or `ImplicitlyAnimatedWidget`, other than
/// `ConsumerWidget` and `HookConsumerWidget`, which Riverpod implements as
/// stateful widgets.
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

  /// Allowed `StatefulWidget` subclasses, keyed by the package that declares
  /// them.
  static const _allowedBases = {
    'flutter_riverpod': {'ConsumerWidget'},
    'hooks_riverpod': {'HookConsumerWidget'},
  };

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!context.isInLibDir) return;
    final visitor = _Visitor(this);
    registry.addClassDeclaration(this, visitor);
    registry.addClassTypeAlias(this, visitor);
  }

  /// Walks the superclass chain. An allowed base sits below `StatefulWidget`
  /// in it, so whichever the walk reaches first decides.
  static bool isStatefulWidget(InterfaceElement element) {
    for (var type = element.supertype; type != null; type = type.superclass) {
      final base = type.element;
      final package = _packageOf(base);
      if (_allowedBases[package]?.contains(base.name) ?? false) return false;
      if (package == 'flutter' && base.name == 'StatefulWidget') return true;
    }
    return false;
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
  void visitClassDeclaration(ClassDeclaration node) =>
      _check(node.declaredFragment?.element, node.namePart.typeName);

  /// A named mixin application, such as `class A = StatefulWidget with M;`.
  @override
  void visitClassTypeAlias(ClassTypeAlias node) =>
      _check(node.declaredFragment?.element, node.name);

  void _check(InterfaceElement? element, Token name) {
    if (element != null && NoStatefulWidget.isStatefulWidget(element)) {
      rule.reportAtToken(name, arguments: [name.lexeme]);
    }
  }
}
