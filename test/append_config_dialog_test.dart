import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/screens/gallery/components/append_config_dialog.dart';

void main() {
  Widget buildTestableWidget({
    required Locale locale,
    required void Function(
      ({int count, bool stopOnExisting, bool fromScratch, bool fetchAll})?,
    ) onResult,
    bool disableFetchAll = false,
  }) {
    return MaterialApp(
      locale: locale,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              final res = await AppendConfigDialog.show(
                context,
                disableFetchAll: disableFetchAll,
              );
              onResult(res);
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
  }

  group('AppendConfigDialog Localization & Mode Selection Tests', () {
    testWidgets('Japanese locale renders icons and localized tooltips without text labels in segments', (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          locale: const Locale('ja'),
          onResult: (_) {},
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('追加設定'), findsOneWidget);
      expect(find.text('取得件数'), findsOneWidget);
      expect(find.text('キャンセル'), findsOneWidget);
      expect(find.text('実行'), findsOneWidget);

      // セグメント内のテキストは削除され、アイコンのみが表示されていること
      expect(find.text('ストップオン'), findsNothing);
      expect(find.text('スキップ'), findsNothing);
      expect(find.text('初めから'), findsNothing);
      expect(find.text('全件取得'), findsNothing);

      expect(find.byIcon(Icons.stop_circle_outlined), findsOneWidget);
      expect(find.byIcon(Icons.skip_next), findsOneWidget);
      expect(find.byIcon(Icons.restart_alt), findsOneWidget);
      expect(find.byIcon(Icons.all_inclusive), findsOneWidget);

      // Tooltip にローカライズされた文字列が設定されていること
      expect(find.byTooltip('ストップオン'), findsOneWidget);
      expect(find.byTooltip('スキップ'), findsOneWidget);
      expect(find.byTooltip('初めから'), findsOneWidget);
      expect(find.byTooltip('全件取得'), findsOneWidget);
    });

    testWidgets('English locale renders icons and localized English tooltips without text labels in segments', (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          locale: const Locale('en'),
          onResult: (_) {},
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Fetch Settings'), findsOneWidget);
      expect(find.text('Fetch Count'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Execute'), findsOneWidget);

      // セグメント内のテキストは削除され、アイコンのみが表示されていること
      expect(find.text('Stop on Existing'), findsNothing);
      expect(find.text('Skip Existing'), findsNothing);
      expect(find.text('From Scratch'), findsNothing);
      expect(find.text('Fetch All'), findsNothing);

      expect(find.byIcon(Icons.stop_circle_outlined), findsOneWidget);
      expect(find.byIcon(Icons.skip_next), findsOneWidget);
      expect(find.byIcon(Icons.restart_alt), findsOneWidget);
      expect(find.byIcon(Icons.all_inclusive), findsOneWidget);

      // Tooltip にローカライズされた英語文字列が設定されていること
      expect(find.byTooltip('Stop on Existing'), findsOneWidget);
      expect(find.byTooltip('Skip Existing'), findsOneWidget);
      expect(find.byTooltip('From Scratch'), findsOneWidget);
      expect(find.byTooltip('Fetch All'), findsOneWidget);
    });

    testWidgets('Selecting From Scratch icon returns correct configuration', (tester) async {
      ({int count, bool stopOnExisting, bool fromScratch, bool fetchAll})? result;

      await tester.pumpWidget(
        buildTestableWidget(
          locale: const Locale('en'),
          onResult: (res) => result = res,
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // "restart_alt" アイコン（From Scratch）をタップ
      await tester.tap(find.byIcon(Icons.restart_alt));
      await tester.pumpAndSettle();

      // "Execute" ボタンをタップ
      await tester.tap(find.text('Execute'));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.count, 100);
      expect(result!.stopOnExisting, isFalse);
      expect(result!.fromScratch, isTrue);
      expect(result!.fetchAll, isFalse);
    });

    testWidgets('Editing count and selecting Skip icon returns modified configuration', (tester) async {
      ({int count, bool stopOnExisting, bool fromScratch, bool fetchAll})? result;

      await tester.pumpWidget(
        buildTestableWidget(
          locale: const Locale('ja'),
          onResult: (res) => result = res,
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // 件数を 50 に書き換え
      final countField = find.byType(TextField);
      await tester.enterText(countField, '50');
      await tester.pumpAndSettle();

      // "skip_next" アイコン（スキップ）をタップ
      await tester.tap(find.byIcon(Icons.skip_next));
      await tester.pumpAndSettle();

      // "実行" ボタンをタップ
      await tester.tap(find.text('実行'));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.count, 50);
      expect(result!.stopOnExisting, isFalse);
      expect(result!.fromScratch, isFalse);
      expect(result!.fetchAll, isFalse);
    });

    testWidgets('Selecting Fetch All icon disables count field, shows hint, and returns fetchAll=true with fromScratch=false', (tester) async {
      ({int count, bool stopOnExisting, bool fromScratch, bool fetchAll})? result;

      await tester.pumpWidget(
        buildTestableWidget(
          locale: const Locale('ja'),
          onResult: (res) => result = res,
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.all_inclusive));
      await tester.pumpAndSettle();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.enabled, isFalse);
      expect(find.text('初回ポストまで全件取得（既存のGistデータは保持）'), findsOneWidget);

      await tester.tap(find.text('実行'));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.count, 0);
      expect(result!.stopOnExisting, isFalse);
      expect(result!.fromScratch, isFalse);
      expect(result!.fetchAll, isTrue);
    });

    testWidgets(
      'disableFetchAll=true grays out Fetch All segment, shows disabled tooltip, and ignores tap',
      (tester) async {
        ({int count, bool stopOnExisting, bool fromScratch, bool fetchAll})?
            result;

        await tester.pumpWidget(
          buildTestableWidget(
            locale: const Locale('ja'),
            disableFetchAll: true,
            onResult: (res) => result = res,
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        final segButton = tester.widget<SegmentedButton<AppendFetchMode>>(
          find.byType(SegmentedButton<AppendFetchMode>),
        );
        final fetchAllSegment = segButton.segments.firstWhere(
          (s) => s.value == AppendFetchMode.fetchAll,
        );
        expect(fetchAllSegment.enabled, isFalse);
        expect(find.byTooltip('全件取得・分類済みのため選択不可'), findsOneWidget);

        // 無効化された ∞ アイコンをタップしても選択されず件数入力も有効のまま
        await tester.tap(find.byIcon(Icons.all_inclusive));
        await tester.pumpAndSettle();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.enabled, isTrue);
        expect(
          find.text('初回ポストまで全件取得（既存のGistデータは保持）'),
          findsNothing,
        );

        await tester.tap(find.text('実行'));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.fetchAll, isFalse);
        expect(result!.stopOnExisting, isTrue);
      },
    );
  });
}
