import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

const _surface = ValueKey('info-table-surface');
const _table = ValueKey('info-table');
const _label = 'Исполнитель альбома';
const _value = 'Исполнитель с очень длинным названием';
const _technicalLabel = 'Длительность';
const _technicalValue = '3:48';

Future<void> _mount(
  WidgetTester tester, {
  required double width,
  required double scale,
  required TextDirection direction,
  Brightness brightness = Brightness.dark,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 900);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: kiyoraTheme(brightness),
      home: Directionality(
        textDirection: direction,
        child: MediaQuery(
          data: MediaQueryData(
            size: Size(width, 900),
            textScaler: TextScaler.linear(scale),
          ),
          child: const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(KiyoraMetrics.space20),
              child: RepaintBoundary(
                key: _surface,
                child: InfoTable(
                  key: _table,
                  sections: [
                    InfoSection(
                      key: ValueKey('metadata-section'),
                      title: 'Композиция',
                      children: [
                        InfoRow(
                          key: ValueKey('metadata-row'),
                          label: _label,
                          value: _value,
                        ),
                        InfoRow(label: 'Год выпуска', value: '2026'),
                      ],
                    ),
                    TechnicalDetailsTable(
                      key: ValueKey('technical-section'),
                      fields: [
                        (_technicalLabel, _technicalValue),
                        ('Кодек', 'FLAC · 24 бит · 48 кГц'),
                        ('Размер файла', ''),
                      ],
                    ),
                    SettingsGroup(
                      title: 'Дополнительно',
                      children: [Text('Короткое значение')],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _selectable(String value) => find.byWidgetPredicate(
  (widget) => widget is SelectableText && widget.data == value,
);

double _start(Rect rect, TextDirection direction) =>
    direction == TextDirection.ltr ? rect.left : rect.right;

double _end(Rect rect, TextDirection direction) =>
    direction == TextDirection.ltr ? rect.right : rect.left;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final loader = FontLoader('packages/kiyora_ui/Noto Sans');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(
        rootBundle.load('packages/kiyora_ui/fonts/NotoSans-$weight.ttf'),
      );
    }
    await loader.load();
  });

  for (final width in [320.0, 360.0, 393.0, 412.0, 600.0, 900.0, 1280.0]) {
    for (final scale in [1.0, 1.15, 1.3, 1.5, 2.0]) {
      for (final direction in TextDirection.values) {
        testWidgets('table ${width}dp ×$scale ${direction.name}', (
          tester,
        ) async {
          await _mount(
            tester,
            width: width,
            scale: scale,
            direction: direction,
          );
          expect(tester.takeException(), isNull);
          final table = tester.getRect(find.byKey(_table));
          expect(table.width, width - 2 * KiyoraMetrics.space20);

          final label = tester.getRect(find.text(_label));
          final value = tester.getRect(_selectable(_value));
          final row = tester.getRect(
            find.byKey(const ValueKey('metadata-row')),
          );
          final metadata = tester.getRect(
            find.byKey(const ValueKey('metadata-section')),
          );
          final technical = tester.getRect(
            find.byKey(const ValueKey('technical-section')),
          );
          final technicalLabel = tester.getRect(find.text(_technicalLabel));
          final technicalValue = tester.getRect(_selectable(_technicalValue));
          final settings = tester.getRect(find.text('Короткое значение'));
          final contentStart =
              _start(table, direction) +
              (direction == TextDirection.ltr ? 1 : -1) * KiyoraMetrics.space12;

          expect(_start(label, direction), closeTo(contentStart, .01));
          expect(row.width, table.width);
          expect(label.top - row.top, closeTo(KiyoraMetrics.space8, .01));
          expect(
            row.bottom -
                (label.bottom > value.bottom ? label.bottom : value.bottom),
            closeTo(KiyoraMetrics.space8, .01),
          );
          expect(
            technical.top - metadata.bottom,
            closeTo(KiyoraMetrics.space20, .01),
          );
          expect(_start(technicalLabel, direction), _start(label, direction));
          expect(_start(technicalValue, direction), _start(value, direction));
          expect(settings.width, table.width);
          expect(find.text('Размер файла'), findsNothing);
          for (final rect in [label, value, technicalLabel, technicalValue]) {
            expect(rect.left, greaterThanOrEqualTo(table.left));
            expect(rect.right, lessThanOrEqualTo(table.right));
          }

          // An ordinary 360dp sheet (with its 20dp outer gutters) and wider
          // surfaces should retain columns at regular and moderate scaling.
          // Large text on compact screens must instead have the entire row.
          final stacked =
              scale == 2 && width <= 412 ||
              scale >= 1.3 && width == 320 ||
              scale >= 1.5 && width == 360;
          if (stacked) {
            expect(_start(value, direction), _start(label, direction));
            expect(value.top, greaterThan(label.top));
            expect(value.width, label.width);
          } else {
            expect(value.top, label.top);
            expect(
              label.width / (label.width + value.width),
              closeTo(.44, .001),
            );
            final gap = (_start(value, direction) - _end(label, direction))
                .abs();
            expect(gap, closeTo(KiyoraMetrics.space12, .01));
          }
        });
      }
    }
  }

  for (final scale in [1.0, 2.0]) {
    testWidgets('standalone row fills loose 320dp constraint ×$scale', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: const Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  child: Align(
                    child: InfoRow(label: _label, value: _value),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final row = tester.getRect(find.byType(InfoRow));
      final label = tester.getRect(find.text(_label));
      final value = tester.getRect(_selectable(_value));
      expect(row.width, 320);
      expect(label.left - row.left, KiyoraMetrics.space12);
      expect(row.right - value.right, closeTo(KiyoraMetrics.space12, .01));
      expect(
        row.bottom -
            (label.bottom > value.bottom ? label.bottom : value.bottom),
        closeTo(KiyoraMetrics.space8, .01),
      );
      if (scale == 1) {
        expect(value.top, label.top);
      } else {
        expect(value.top, greaterThan(label.top));
      }
    });
  }

  for (final (name, width, scale, direction, brightness) in [
    ('phone-dark', 360.0, 1.0, TextDirection.ltr, Brightness.dark),
    ('phone-large-text', 360.0, 2.0, TextDirection.ltr, Brightness.dark),
    ('desktop-rtl-light', 600.0, 1.3, TextDirection.rtl, Brightness.light),
  ]) {
    testWidgets('table golden $name', (tester) async {
      await _mount(
        tester,
        width: width,
        scale: scale,
        direction: direction,
        brightness: brightness,
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(_surface),
        matchesGoldenFile('goldens/info_table/$name.png'),
      );
    });
  }
}
