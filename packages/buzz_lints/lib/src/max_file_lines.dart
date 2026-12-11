import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';

/// Caps every file under `lib/` at [maxLines] lines.
///
/// Split a file that grows past the cap; never raise the cap to admit it.
class MaxFileLines extends AnalysisRule {
  MaxFileLines()
    : super(name: code.lowerCaseName, description: code.problemMessage);

  static const maxLines = 1200;

  static const code = LintCode(
    'max_file_lines',
    'This file has {0} lines, over the $maxLines-line limit.',
    correctionMessage:
        'Split it, for example by moving private widgets into part files.',
    severity: DiagnosticSeverity.WARNING,
  );

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!context.isInLibDir) return;
    registry.addCompilationUnit(this, _Visitor(this, context));
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitCompilationUnit(CompilationUnit node) {
    final content = context.currentUnit?.content;
    if (content == null) return;
    final lines = lineCount(content);
    if (lines > MaxFileLines.maxLines) {
      rule.reportAtOffset(0, 0, arguments: [lines]);
    }
  }
}

/// Counts lines the way `wc -l` does for a file that ends in a newline, and
/// counts an unterminated last line too.
int lineCount(String content) {
  if (content.isEmpty) return 0;
  final newlines = '\n'.allMatches(content).length;
  return content.endsWith('\n') ? newlines : newlines + 1;
}
