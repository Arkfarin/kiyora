import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/widgets/selected_builder.dart';

class _TrackedValue<T> extends ValueNotifier<T> {
  _TrackedValue(super.value);

  bool get listening => hasListeners;
}

void main() {
  testWidgets('unrelated notifications do not rebuild a selected subtree', (
    tester,
  ) async {
    final source = _TrackedValue((session: 'a', hasLibrary: true, busy: false));
    addTearDown(source.dispose);
    var builds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: SelectedBuilder(
          listenable: source,
          select: () => (source.value.session, source.value.hasLibrary),
          builder: (_, value) {
            builds++;
            return Text('${value.$1}:${value.$2}');
          },
        ),
      ),
    );
    expect(builds, 1);
    for (var i = 0; i < 50; i++) {
      source.value = (session: 'a', hasLibrary: true, busy: i.isEven);
      await tester.pump();
    }
    expect(builds, 1);
    source.value = (session: 'b', hasLibrary: true, busy: false);
    await tester.pump();
    expect(builds, 2);
    expect(find.text('b:true'), findsOneWidget);
    source.value = (session: 'b', hasLibrary: false, busy: false);
    await tester.pump();
    expect(builds, 3);
    expect(find.text('b:false'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(source.listening, isFalse);
  });
}
