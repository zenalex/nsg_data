import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:nsg_data/nsg_data.dart';

class _Controller extends NsgBaseController {
  void show(GetStatus<NsgBaseControllerData> value) => status = value;

  void wake() => refresh();
}

/// Уведомляет контроллер в том же кадре, в котором `obx` уходит из дерева.
class _NotifyOnInit extends StatefulWidget {
  const _NotifyOnInit(this.notify);

  final VoidCallback notify;

  @override
  State<_NotifyOnInit> createState() => _NotifyOnInitState();
}

class _NotifyOnInitState extends State<_NotifyOnInit> {
  @override
  void initState() {
    super.initState();
    widget.notify();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void main() {
  _Controller create() => _Controller()..show(GetStatus.success(NsgBaseController.emptyData));

  testWidgets('уведомление в кадре снятия obx не будит размонтированный элемент', (tester) async {
    final controller = create();
    await tester.pumpWidget(controller.obx((_) => const SizedBox(key: Key('content'))));
    expect(find.byKey(const Key('content')), findsOneWidget);

    await tester.pumpWidget(_NotifyOnInit(controller.wake));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('content')), findsNothing);
  });

  testWidgets('живой obx по-прежнему перестраивается', (tester) async {
    final controller = create();
    var builds = 0;
    await tester.pumpWidget(
      controller.obx((_) {
        builds++;
        return const SizedBox.shrink();
      }),
    );
    expect(builds, 1);

    controller.wake();
    await tester.idle();
    await tester.pump();
    expect(builds, 2);

    controller.wake();
    await tester.idle();
    await tester.pump();
    expect(builds, 3);
  });
}
