import 'package:daily_assistant/app.dart';
import 'package:daily_assistant/data/timetable_repository.dart';
import 'package:daily_assistant/models/deadline.dart';
import 'package:daily_assistant/ui/swipe_action_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('home completion preserves the next schedule row state', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final now = DateTime.now();
    await tester.pumpWidget(
      DailyAssistantApp(
        repository: TimetableRepository(),
        initialDeadlines: [
          Deadline(
            id: 'first',
            title: '第一条',
            dueAt: now.add(const Duration(days: 1)),
            createdAt: now,
            updatedAt: now,
          ),
          Deadline(
            id: 'second',
            title: '下一条',
            dueAt: now.add(const Duration(days: 2)),
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('第一条'));
    final nextRow = find.ancestor(
      of: find.text('下一条'),
      matching: find.byType(SwipeActionRow),
    );
    final nextState = tester.state(nextRow);
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('第一条')),
    );
    for (var i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(-10, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('第一条'), findsNothing);
    expect(tester.state(nextRow), same(nextState));
    expect(tester.takeException(), isNull);
  });

  testWidgets('reveals an action after swiping left', (tester) async {
    var edits = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              child: SwipeActionRow(
                backgroundColor: Colors.white,
                actions: [
                  SwipeAction(
                    label: '编辑',
                    icon: Icons.edit_outlined,
                    backgroundColor: Colors.blue,
                    foregroundColor: Colors.white,
                    onPressed: () => edits++,
                  ),
                ],
                child: Container(
                  height: 64,
                  color: Colors.white,
                  alignment: Alignment.center,
                  child: const Text('考试'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.drag(find.text('考试'), const Offset(-120, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();

    expect(edits, 1);
  });

  testWidgets('triggers full swipe only after passing the actions', (
    tester,
  ) async {
    var toggles = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              child: SwipeActionRow(
                backgroundColor: Colors.white,
                onFullSwipe: () => toggles++,
                actions: [
                  SwipeAction(
                    label: '编辑',
                    icon: Icons.edit_outlined,
                    backgroundColor: Colors.blue,
                    foregroundColor: Colors.white,
                    onPressed: () {},
                  ),
                ],
                child: Container(
                  height: 64,
                  color: Colors.white,
                  alignment: Alignment.center,
                  child: const Text('日程'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.drag(find.text('日程'), const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(toggles, 0);

    await tester.drag(find.text('日程'), const Offset(-220, 0));
    await tester.pumpAndSettle();
    expect(toggles, 1);
  });
}
