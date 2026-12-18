import 'package:feathernote/core/providers/shared_preferences_provider.dart';
import 'package:feathernote/core/widgets/feather_search_bar.dart';
import 'package:feathernote/core/widgets/feather_tag_chip.dart';
import 'package:feathernote/features/notes/domain/models/note.dart';
import 'package:feathernote/features/notes/presentation/screens/note_edit_screen.dart';
import 'package:feathernote/features/notes/presentation/widgets/note_card.dart';
import 'package:feathernote/features/notes/presentation/widgets/note_editor_toolbar.dart';
import 'package:feathernote/features/settings/data/repositories/shared_prefs_settings_repository.dart';
import 'package:feathernote/features/settings/domain/models/app_settings.dart';
import 'package:feathernote/features/settings/presentation/controllers/settings_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void setSurface(WidgetTester tester, Size size) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
  }

  Future<Widget> buildEditor({
    double textScale = 1,
    EdgeInsets padding = EdgeInsets.zero,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    return ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        settingsProvider.overrideWith(
          (ref) => SettingsNotifier(
            SharedPrefsSettingsRepository(prefs),
            const AppSettings(autoCheckUpdate: false),
          ),
        ),
      ],
      child: MaterialApp(
        builder: (context, child) {
          final mediaQuery = MediaQuery.of(context);
          return MediaQuery(
            data: mediaQuery.copyWith(
              textScaler: TextScaler.linear(textScale),
              padding: padding,
              viewPadding: padding,
            ),
            child: child!,
          );
        },
        home: const NoteEditScreen(noteId: 'new'),
      ),
    );
  }

  testWidgets('标签筛选触控高度至少为 44', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: FeatherTagChip(label: '全部')),
      ),
    );

    expect(
      tester.getSize(find.byType(FeatherTagChip)).height,
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('可删除标签与删除按钮触控高度至少为 44', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 46,
            child: FeatherTagChip(label: '工作', onDeleted: () {}),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byTooltip('移除标签 工作')).height,
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('笔记卡片的更多操作按钮至少为 44', (tester) async {
    final now = DateTime.now();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 280,
              child: NoteCard(
                note: Note(
                  id: 'note-1',
                  title: '测试笔记',
                  content: '正文',
                  createdAt: now,
                  updatedAt: now,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(
      tester.getSize(find.byTooltip('更多操作')).height,
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('搜索清空按钮至少为 44', (tester) async {
    final controller = TextEditingController(text: 'Flutter');
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: FeatherSearchBar(controller: controller)),
      ),
    );

    expect(
      tester.getSize(find.byTooltip('清空搜索')).height,
      greaterThanOrEqualTo(44),
    );
  });

  testWidgets('编辑模式切换和 Markdown 按钮至少为 44', (tester) async {
    setSurface(tester, const Size(398, 800));
    await tester.pumpWidget(await buildEditor());
    await tester.pump();

    final editTab = find.ancestor(
      of: find.text('编辑'),
      matching: find.byType(AnimatedContainer),
    );
    expect(tester.getSize(editTab).height, greaterThanOrEqualTo(44));
    expect(
      tester.getSize(find.byTooltip('大标题 (H1)')).height,
      greaterThanOrEqualTo(44),
    );
    final addTagButton = find.ancestor(
      of: find.text('标签'),
      matching: find.byType(InkWell),
    );
    expect(tester.getSize(addTagButton).width, lessThan(120));
  });

  testWidgets('底部工具栏避开 Android 手势区域', (tester) async {
    setSurface(tester, const Size(360, 800));
    await tester.pumpWidget(
      await buildEditor(padding: const EdgeInsets.only(bottom: 24)),
    );
    await tester.pump();

    final toolbarRect = tester.getRect(find.byType(NoteEditorToolbar));
    expect(toolbarRect.bottom, lessThanOrEqualTo(800 - 24));
  });

  testWidgets('320 宽且放大字体时编辑页不溢出，分享入口仍可访问', (tester) async {
    setSurface(tester, const Size(320, 700));
    await tester.pumpWidget(await buildEditor(textScale: 1.3));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byTooltip('分享书笺卡片'), findsNothing);

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    expect(find.text('分享书笺卡片'), findsOneWidget);
  });
}
