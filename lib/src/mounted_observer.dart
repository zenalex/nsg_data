import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

/// [Observer], который не будит элемент, уже снятый с экрана.
///
/// GetX откладывает перестройку микрозадачей. Если уведомление пришло в том же
/// кадре, в котором навигатор убирает виджет, микрозадача выполняется уже после
/// размонтирования. В debug это assert `_lifecycleState != defunct` в
/// `markNeedsBuild`, в release такой вызов ничего не делает.
class MountedObserver extends Observer {
  const MountedObserver({super.key, required super.builder});

  @override
  StatelessElement createElement() => _MountedObserverElement(this);
}

class _MountedObserverElement extends ObxElement {
  _MountedObserverElement(super.widget);

  @override
  void getUpdate() {
    if (disposers == null) return;
    scheduleMicrotask(() {
      if (mounted) markNeedsBuild();
    });
  }
}
