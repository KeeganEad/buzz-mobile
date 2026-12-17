import 'package:flutter/widgets.dart';

class FlatListSections extends InheritedWidget {
  const FlatListSections({super.key, required super.child});
  @override
  bool updateShouldNotify(FlatListSections oldWidget) => false;
}
