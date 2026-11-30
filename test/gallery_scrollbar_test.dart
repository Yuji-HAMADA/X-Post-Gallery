import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_post_gallery/screens/gallery/components/aspect_ratio_grid_view.dart';

void main() {
  testWidgets('AspectRatioGridView は細身・常時表示・ドラッグ操作可能な縦スクロールバーを表示し移動できる', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    final items = List<int>.generate(40, (i) => i);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 600,
            child: AspectRatioGridView<int>(
              items: items,
              columnCount: 2,
              scrollController: controller,
              getImageUrl: (_) => '',
              itemBuilder: (_, item, _) => ColoredBox(
                color: Colors.grey.shade800,
                child: Center(child: Text('Item $item')),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scrollbarFinder = find.byType(RawScrollbar);
    expect(scrollbarFinder, findsOneWidget);

    final scrollbar = tester.widget<RawScrollbar>(scrollbarFinder);
    expect(scrollbar.thumbVisibility, isTrue);
    expect(scrollbar.interactive, isTrue);
    expect(scrollbar.thickness, 4.0);
    expect(scrollbar.controller, same(controller));
    expect(controller.offset, 0.0);

    // 右端のスクロールバーをドラッグして下方へ移動できること
    await tester.dragFrom(const Offset(358, 30), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(0.0));
  });
}
