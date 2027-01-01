import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:nsg_data/nsg_data.dart';
import 'nsg_data_delete.dart';
import 'nsg_data_paramList.dart';

class NsgDataItem {
  int? maxDecimalPlaces;

  static String nameOwnerId = 'ownerId';

  List<String>? loadReferenceDefault;

  ///Get API path for request Items
  String get apiRequestItems {
    throw Exception('api Request Items is not overrided');
  }

  ///Get API path for posting Items
  String get apiPostItems => '$apiRequestItems/Post';

  ///Get API path for delete Items
  String get apiDeleteItems => '$apiRequestItems/Delete';

  ///Имя поля для фильтрации в контроллере по периоду
  ///Используется, например, в NsgListPage
  ///Если не задано, то считается, что фильтрация по периоду запрещена
  String get periodFieldName => '';

  ///Это распределенный объект
  bool get isDistributed => false;

  ///Возвращает уникальный идентификатор владельца
  String get id => '';

  set id(String value) {
    assert(primaryKeyField.isNotEmpty);
    this[primaryKeyField] = value;
  }

  ///Возвращает идентификатор владельца
  ///Используется для привязки строк к табличной части
  String get ownerId => '';

  ///Устанавливает идентификатор владельца
  ///Используется для привязки строк к табличной части
  set ownerId(String value) => setFieldValue(nameOwnerId, value);

  ///Признак того: что для создания элемента должно производится на серверной стороне
  ///У объекта на сервере будет вызван метод Create
  bool get createOnServer => false;

  ///Время загрузки элемента с сервера. Используется для сравнения элементов: а также,
  ///для удаления устаревших элементов из кэша
  int loadTime = 0;

  ///Текущее состояние редактирования объекта (новый, сохранен и т.п.)
  NsgDataItemState state = NsgDataItemState.unknown;

  ///Текущее состояние жизненного цикла объекта (создан, помечен на удаление и т.п.)
  NsgDataItemDocState _docState = NsgDataItemDocState.created;
  // ignore: unnecessary_getters_setters
  NsgDataItemDocState get docState => _docState;
  set docState(NsgDataItemDocState value) {
    // if (value == NsgDataItemDocState.created && newTableLogic) {
    //   print('created');
    // }
    _docState = value;
  }

  NsgDataStorageType storageType = NsgDataStorageType.server;

  bool isModified = false;

  String get typeName => runtimeType.toString();

  ///------------------------------------
  ///Методы для наследования классов БД
  ///------------------------------------
  ///Возможно ли наследование от данного класса
  bool get allowExtend => false;

  ///Имя поля для хранения значений дополнительных полейrride
  String get additionalDataField => '';

  ///Имя поля, содержащего реальный тип данных
  String get extensionTypeField => '';

  ///Запрещено отправлять массовый POST обектов
  ///Пример такого объекта - FileItem с сохранением картинок в minIO
  bool get postArrayIsForbidden => false;

  ///Адаптер доступа к serverpod. Если не задан у объекта, будет взят из remoteProvider.
  NsgServerpodAdapter? get serverpodAdapter => null;

  ///Объект прочитан с серверной базы данных
  bool isReadFromServer = false;

  ///Время последнего изменения объекта
  DateTime get lastChangeTime {
    if (fieldValues.fields.containsKey('lastChangeTime')) {
      return fieldValues.fields['lastChangeTime'] as DateTime;
    }
    return DateTime.now();
  }

  ///------------------------------------
  ///Методы сериализации и десериализации
  ///------------------------------------
  ///Чтение полей объекта из JSON
  void fromJson(Map<String, dynamic> json) {
    json.forEach((name, jsonValue) {
      if (fieldList.fields.containsKey(name)) {
        setFieldValue(name, jsonValue);
      }
    });
    if (json.containsKey('state')) {
      state = NsgDataItemState.values[json['state']];
    } else if (isNotEmpty) {
      //Сервер не прислал состояние объекта. Так вела себя узкая выборка (neededFields)
      //до фикса NsgServerClasses#3: она возвращает строки таблицы в памяти, у которых
      //состояния нет, и ключа в ответе не было вовсе.
      //
      //Объект при этом приехал из выдачи сервера и его идентификатор заполнен — значит
      //на сервере он есть и это не создание. Оставить умолчание unknown нельзя: сервер
      //выбирает INSERT/UPDATE по состоянию, пришедшему от клиента, и, получив unknown,
      //не делает ни того, ни другого — POST возвращает 200 и молча ничего не пишет
      //(NSG-SOFT/futbolista-tasks#1602).
      //
      //Собственную сериализацию это не задевает: toJson всегда пишет state, поэтому
      //объекты из локальной БД и клиентские копии сюда не попадают.
      state = NsgDataItemState.fill;
    }
    if (json.containsKey('docState')) {
      docState = NsgDataItemDocState.values[json['docState']];
    }
    // if (json.containsKey('newTableLogic')) {
    //   newTableLogic |= json.containsKey('newTableLogic') && json['newTableLogic'] == 'true';
    // }
    //Чтение дополнительных полей расширяемого типа
    if (allowExtend && additionalDataField.isNotEmpty) {
      _readAdditionalData(json[additionalDataField]);
    }
    //Проставляем время чтения объекта для определения версии и срока жизни
    loadTime = DateTime.now().microsecondsSinceEpoch;
  }

  ///Разбор поля дополнительных свойств расширяемого типа (allowExtend).
  ///
  ///Значение — JSON-документ, лежащий в строковом поле. Пустое или
  ///отсутствующее значение означает «дополнительных полей нет», а не ошибку:
  ///сервер такое поле просто не отдаёт — он вообще не присылает поля со
  ///значением по умолчанию. Своя же сериализация до фикса писала здесь пустую
  ///строку, и такие записи уже лежат в локальной БД и в клиентских снимках —
  ///их надо уметь прочитать, а не падать на них.
  ///
  ///⚠️ Ошибка разбора гасится ЗДЕСЬ, на объекте, и это принципиально. Одно
  ///нечитаемое значение обязано стоить дополнительных полей одного объекта, а
  ///не всей выборки: общий catch выше по стеку превращает один битый объект в
  ///«данных нет вовсе» (zenalex/footballers_diary_app#655 — на пустом поле у
  ///логотипа команды молча разваливался весь снимок стартового экрана).
  void _readAdditionalData(dynamic raw) {
    if (raw == null) return;
    Object? decoded;
    if (raw is Map) {
      decoded = raw;
    } else {
      var text = raw.toString().trim();
      if (text.isEmpty) return;
      try {
        decoded = jsonDecode(text);
      } catch (e) {
        debugPrint('$typeName.$additionalDataField: значение не является JSON, дополнительные поля пропущены ($e)');
        return;
      }
    }
    if (decoded is! Map) return;
    decoded.forEach((name, jsonValue) {
      var fieldName = name.toString();
      if (fieldList.fields.containsKey(fieldName)) {
        setFieldValue(fieldName, jsonValue);
      }
    });
  }

  ///Прочитать объект из СВОЕЙ сериализации, а не из ответа сервера.
  ///
  ///Снимок, черновик, локальный кэш — всё, что писал сам клиент через [toJson].
  ///Отличие от [fromJson] ровно одно: строки табличной части сохраняют
  ///прочитанный `docState` вместо принудительного `saved`.
  ///
  ///**Зачем.** При `newTableLogic` удалённая строка не выкидывается из таблицы,
  ///а помечается: `docState = deleted`. [toJson] пишет у такой строки только
  ///первичный ключ — серверу для удаления больше ничего не нужно. Прочитав этот
  ///же json обычным [fromJson], мы получали бы ЖИВУЮ и ПУСТУЮ строку: пометка
  ///затёрта, полей нет. В заявке на матч это выглядело так, что убранный игрок
  ///возвращается в состав безымянной строкой, а его удаление не уезжает на
  ///сервер вовсе (NSG-SOFT/futbolista-tasks#1837, #1392).
  ///
  ///**Почему нельзя просто перестать затирать.** Принудительный `saved` держит
  ///удаление строк для ОТВЕТОВ СЕРВЕРА: своего состояния строк он в общем
  ///случае не присылает, а без `saved` строку потом не удалить — `removeRow`
  ///помечает удалённой только сохранённую. Хуже того, состояние сервер иногда
  ///присылает, и его `Marked = 2` — то же числовое значение, что у
  ///[NsgDataItemDocState.deleted]. То есть «сохранять docState, если он есть в
  ///json» показало бы помеченные на сервере строки удалёнными во всех
  ///табличных частях приложения. Поэтому режим включает только тот, кто ТОЧНО
  ///читает свою же запись.
  void restoreFromJson(Map<String, dynamic> json) {
    final previous = fieldValues.keepRowDocState;
    fieldValues.keepRowDocState = true;
    try {
      fromJson(json);
    } finally {
      fieldValues.keepRowDocState = previous;
    }
  }

  ///Запись полей объекта в JSON
  Map<String, dynamic> toJson({List<String> excludeFields = const []}) {
    //#1394: сериализация читает все заполненные поля - это не нужды экрана.
    if (!kReleaseMode && NsgFieldUsage.collect) NsgFieldUsage.beginInternalAccess();
    try {
      return _toJsonBody(excludeFields);
    } finally {
      if (!kReleaseMode && NsgFieldUsage.collect) NsgFieldUsage.endInternalAccess();
    }
  }

  Map<String, dynamic> _toJsonBody(List<String> excludeFields) {
    var map = <String, dynamic>{};

    if (remoteProvider.newTableLogic && docState == NsgDataItemDocState.deleted) {
      map[primaryKeyField] = id;
    } else {
      for (var name in fieldList.fields.keys) {
        if (excludeFields.contains(name)) continue;
        var value = fieldList.fields[name];
        if (fieldValues.fields.containsKey(name)) {
          var jsonValue = value!.convertToJson(getFieldValue(name));
          //Незаполненное поле дополнительных свойств не пишем вовсе — ровно
          //так его отдаёт сервер. Пустая строка здесь не «пустой документ», а
          //невалидный JSON: разбор своего же вывода на ней падал.
          if (allowExtend && name == additionalDataField && (jsonValue == null || jsonValue.toString().trim().isEmpty)) {
            continue;
          }
          map[name] = jsonValue;
        }
      }
    }
    //запись типа для наследуемых типов
    if (allowExtend) {
      map[extensionTypeField] = typeName;
    }
    map['state'] = state.index;
    map['docState'] = docState.index;
    map['newTableLogic'] = remoteProvider.newTableLogic;
    //сериализация дополнительных полей
    //или сделать на сервере или надо знать какие поля являются дополнительными
    if (allowExtend) {}
    return map;
  }

  ///Создание нового экземпляра объекта данного типа
  ///Метод необходим из-за отсутствии рефлексии и невозможности создания объекта по его типу
  NsgDataItem getNewObject() {
    throw Exception('getNewObject for type {runtimeType} is not defined');
  }

  ///Инициализация объекта. Создание всех полей. Выполняется один раз при запуске программы при построении всех объектов
  void initialize() {
    throw Exception('initialize for type {runtimeType} is not defined');
  }

  ///Возвращает список полей объекта.
  ///Внимание! это единый список для всех объектов данного типа
  NsgFieldList get fieldList => NsgDataClient.client.getFieldList(runtimeType);

  ///Список дополнительных параметров
  NsgParamList get paramList => NsgDataClient.client.getParamList(runtimeType);

  ///Список id предопределенных объектов
  List<String> get predefinedList => NsgDataClient.client.getPredefinedList(runtimeType);

  ///Значения полей объекта
  ///Так как поля обшие, значения храняться в отдельном объекте для экономии памяти
  ///Хранятся только значения, отличные от значений по умолчанию
  final NsgFieldValues fieldValues = NsgFieldValues();

  ///Добавление ногого поля в объект
  ///Вызывается при инициализации
  void addField(NsgDataField field, {bool primaryKey = false, String? presentation}) {
    var name = field.name;
    assert(!fieldList.fields.containsKey(name));
    fieldList.fields[name] = field;
    if (primaryKey) {
      assert(primaryKeyField == '');
      primaryKeyField = name;
    }
    if (presentation != null) field.presentation = presentation;
  }

  ///Добавление предопределенного объекта
  ///Вызывается при инициализации
  void addPredefined(NsgDataItem item) {
    assert(item.runtimeType == runtimeType);
    var id = item.id;
    assert(!predefinedList.contains(id));
    predefinedList.add(id);
  }

  ///Получить поле объекта по его имени
  NsgDataField getField(String name) {
    assert(fieldList.fields.containsKey(name), 'containsKey >> $name');
    var value = fieldList.fields[name]!;
    return value;
  }

  ///Приверка является ли поле ссылкой на другой объект (ссылочный тип)
  bool isReferenceField(String name) {
    return getField(name) is NsgDataBaseReferenceField;
  }

  ///Получить значение поля объекта по имени поля
  ///Если значение не присваивалось, то будет возвращено значение по умолчению, если
  ///allowNullValue == false или null, если allowNullValue == true
  dynamic getFieldValue(String name, {bool allowNullValue = false}) {
    //#1394: сбор фактических обращений к полям. В release ветка вырезается по kReleaseMode;
    //profile оставлен намеренно — замеры делаются в нём, debug-веб для этого слишком медленный.
    if (!kReleaseMode && NsgFieldUsage.collect) NsgFieldUsage.record(typeName, name);
    //Чтение табличной части, которую не загружали. Проверяем ДО выхода по containsKey:
    //первое же чтение материализует туда пустой список, и дальше отличить будет нечем.
    //
    //Только не в релизе. getFieldValue зовёт каждый сгенерированный геттер — это самый
    //горячий метод слоя данных, и два лишних lookup'а на каждое чтение поля стоят дороже,
    //чем всё, что мы выигрывали сужением (замер к #1383: выигрыша в скорости выборки нет,
    //объём снимает сжатие ответов). Промах, который действительно нужно ловить в проде, —
    //ненайденный референт, и он проверяется в своей ветке, бесплатно для удачного пути
    //(NsgDataReferenceField.getReferent).
    if (!kReleaseMode &&
        NsgFieldUsage.reportUnloadedTables &&
        !fieldValues.loadedTables.contains(name) &&
        fieldList.fields[name] is NsgDataReferenceListField) {
      _reportUnloadedTable(name);
    }
    if (fieldValues.fields.containsKey(name)) {
      return fieldValues.fields[name];
    } else {
      //Проверка на наличие поля в списке полей объекта
      assert(fieldList.fields.containsKey(name), '!!! Не существует поля с именем: $name в объекте: $typeName');
      //Проверка не является ли поле пустым (умышленно не читалось из БД, следовательно, нельзя брать значение из него)
      //В debug это падение, в release — молчаливый defaultValue, поэтому рядом хук телеметрии (#1394).
      if (fieldValues.emptyFields.contains(name)) {
        //Сначала лог (и телеметрия), и только потом — падение, если строгость включена.
        //Assert обрывает поддерево на первом нарушении и прячет остальные, поэтому для
        //ПОИСКА промахов он не годится: список собирается логом за один прогон.
        NsgFieldUsage.reportEmptyFieldAccess(typeName, name);
        assert(!NsgFieldUsage.strictEmptyFields, '!!! Чтение незапрошенного поля: $name в объекте: $typeName');
      }
      if (allowNullValue) return null;
      if (fieldList.fields[name] is NsgDataReferenceListField) {
        var newvalue = fieldList.fields[name]!.defaultValue;
        fieldValues.fields[name] = newvalue;
        return newvalue;
      }
      return fieldList.fields[name]!.defaultValue;
    }
  }

  ///Установить значение поля
  void setFieldValue(String name, dynamic value) {
    //TODO_FUTURE: убрать этот метод, присваивать значения в setValue полей
    assert(fieldList.fields.containsKey(name), 'object $runtimeType does not contains field $name');
    if (!fieldList.fields.containsKey(name)) {}
    //Записанное значение известно. Часть полей переопределяет setValue и признак сама не снимает.
    fieldValues.emptyFields.remove(name);
    var field = getField(name);
    if (field is NsgDataDoubleField) {
      field.setValue(fieldValues, value);
      return;
    }
    if (value is NsgEnum) {
      value = value.value;
    } else if (value is NsgDataItem) {
      if (fieldList.fields[name] is NsgDataUntypedReferenceField) {
        value = '${value.getFieldValue(value.primaryKeyField)}.${value.typeName}';
      } else {
        value = value.getFieldValue(value.primaryKeyField);
      }
    } else if (value is DateTime) {
      value = value.toIso8601String();
    } else if (value is double) {
      var field = getField(name);
      if (field is NsgDataDoubleField) {
        value = value.nsgRoundToDouble(field.maxDecimalPlaces);
      }
    } else if (name != primaryKeyField) {
      if (value is String) {
        var field = getField(name);
        if (field is NsgDataStringField && value.length > field.maxLength && field.maxLength != 0) {
          value = value.toString().substring(0, field.maxLength);
        } else if (field is NsgDataDoubleField) {
          //TODO_FUTURE: такое впечатление, что весь это метод надо заменить на данную строку.
          //Отложил это изменение, чтобы все не сломать
          field.setValue(fieldValues, value);
          return;
        }
      }
    }
    fieldValues.setValue(this, name, value);
  }

  ///Чтение табличной части, которую не загружали, — такой же промах, как чтение
  ///незапрошенного поля: экран получает пустой список и молча рисует пустоту.
  ///
  ///Объекты, созданные на клиенте, исключены: у нового документа таблицы пусты
  ///законно, а не «не прочитаны». Их отличаем по [isReadFromServer] и состоянию —
  ///иначе сторож завалил бы ложными срабатываниями каждое создание объекта.
  void _reportUnloadedTable(String name) {
    if (!isReadFromServer) return;
    if (state == NsgDataItemState.create) return;
    if (docState == NsgDataItemDocState.created) return;
    NsgFieldUsage.reportEmptyFieldAccess(typeName, name);
    assert(!NsgFieldUsage.strictUnloadedTables, '!!! Чтение незагруженной табличной части: $name в объекте: $typeName');
  }

  ///Клали ли в табличную часть содержимое — с сервера или руками.
  ///Пустая таблица, которую ни разу не загружали, отличается от загруженной и пустой:
  ///первую при слиянии трогать нельзя, иначе она обнулится (#1394).
  bool isTableLoaded(String name) => fieldValues.loadedTables.contains(name);

  ///Пометить поле пустым, т.е. что оно не загружалось из БД
  void setFieldEmpty(String name) {
    if (!fieldList.fields.containsKey(name)) {
      assert(fieldList.fields.containsKey(name), 'object $runtimeType does not contains field $name');
    }
    fieldValues.setEmpty(this, name);
  }

  // ignore: constant_identifier_names
  static const String _PARAM_REMOTE_PROVIDER = 'RemoteProvider';
  NsgDataProvider get remoteProvider {
    if (paramList.params.containsKey(_PARAM_REMOTE_PROVIDER)) {
      return paramList.params[_PARAM_REMOTE_PROVIDER] as NsgDataProvider;
    } else {
      throw Exception('RemoteProvider not set');
    }
  }

  set remoteProvider(NsgDataProvider? value) => paramList.params[_PARAM_REMOTE_PROVIDER] = value;

  NsgServerpodAdapter get resolvedServerpodAdapter {
    final adapter = serverpodAdapter ?? remoteProvider.serverpodAdapter;
    if (adapter == null) {
      throw Exception('Serverpod adapter not set for $typeName');
    }
    return adapter;
  }

  Map<String, dynamic> toServerpodJson({List<String> excludeFields = const []}) {
    return toJson(excludeFields: excludeFields);
  }

  void fromServerpodJson(Map<String, dynamic> json) {
    fromJson(json);
  }

  void fromServerpodValue(dynamic value) {
    if (value is NsgDataItem) {
      copyFieldValues(value);
      state = value.state;
      docState = value.docState;
      loadTime = DateTime.now().microsecondsSinceEpoch;
      return;
    }
    if (value is Map<String, dynamic>) {
      fromServerpodJson(value);
      return;
    }
    final dynamic dynamicValue = value;
    final json = dynamicValue.toJson();
    if (json is! Map<String, dynamic>) {
      throw ArgumentError('Serverpod value for $typeName must be NsgDataItem, Map<String, dynamic>, or expose toJson()');
    }
    fromServerpodJson(json);
  }

  ///В случае ссылочного поля позвращает объект, на который ссылается данное поле
  T getReferent<T extends NsgDataItem?>(String name) {
    assert(fieldList.fields.containsKey(name));
    var field = fieldList.fields[name]!;
    if (field is NsgDataReferenceField) {
      return field.getReferent(this) as T;
    } else if (field is NsgDataEnumReferenceField) {
      return field.getReferent(this) as T;
    }
    throw Exception('field $name is not ReferencedField');
  }

  ///В случае ссылочного поля позвращает объект, на который ссылается данное поле
  ///Допускает возврат null, если ссылка не задана
  T? getReferentOrNull<T extends NsgDataItem?>(String name) {
    assert(fieldList.fields.containsKey(name));
    var field = fieldList.fields[name]!;
    if (field is NsgDataReferenceField) {
      return field.getReferent(this, allowNull: true) as T?;
    } else if (field is NsgDataEnumReferenceField) {
      return field.getReferent(this) as T?;
    } else if (field is NsgDataReferenceListField) {
      // Пока решил возвращать null, т.к. иначе непонятно что возвращать
      return null;
    }
    throw Exception('field $name is not ReferencedField');
  }

  ///В каком из трёх состояний ссылочное поле [name]: ссылка не задана, задана но
  ///объект не дочитан, или дочитан ([NsgReferentState]).
  ///
  ///Зачем это отдельным методом: [getReferent] на промахе отдаёт ПУСТЫШКУ, и она
  ///неотличима от честного «ссылка не заполнена». Решение вида «переопределено
  ///здесь или унаследовано» по объектам принимать нельзя — сравнение с пустышкой
  ///даёт ложное «не совпало», и код молча уходит в ветку «нет данных».
  ///
  ///Различается по СТРОКЕ-ссылке, которую пустышка не подменяет. Побочных
  ///эффектов нет: кэш читается с allowNull, поэтому пустышка не создаётся и в
  ///диагностику ничего не уходит. Сообщает [referentIfLoaded].
  NsgReferentState referentState(String name) {
    return nsgReferentStateOf(
      rawReference: getFieldValue(name).toString(),
      referentResolved: _resolveReferentOrNull(name) != null,
    );
  }

  ///Референт, только если он дочитан. Иначе null — и промах уходит в диагностику
  ///под тем же именем, под которым он приходит из релиза (NsgFieldUsage, метка
  ///`:referent`).
  ///
  ///Зачем null вместо пустышки: гард, написанный на пустышке, глушит промах
  ///дважды. Он убирает мусор с экрана — и вместе с ним убирает то, что объект не
  ///дочитан. Внешне такой гард неотличим от исправного кода, и найти его можно
  ///только перечитав вёрстку.
  ///
  ///[T] — ожидаемый тип. Нетипизированная ссылка может законно указывать на
  ///другой тип, поэтому несовпадение типа — это null БЕЗ сообщения о промахе:
  ///объект дочитан, просто он не тот.
  ///
  ///Звать из кода экрана или бизнес-логики. Из загрузчика — нельзя: дедуп
  ///NsgFieldUsage пропускает лишь ПЕРВОЕ событие пары «тип.поле» за сессию, и
  ///проба, сделанная до того как данные доехали, съест слот настоящего промаха
  ///(#1547).
  T? referentIfLoaded<T extends NsgDataItem>(String name) {
    var referent = _resolveReferentOrNull(name);
    var state = nsgReferentStateOf(rawReference: getFieldValue(name).toString(), referentResolved: referent != null);
    if (state != NsgReferentState.loaded) {
      if (state == NsgReferentState.missing) {
        NsgFieldUsage.reportMissingReferent(typeName, name);
      }
      return null;
    }
    return referent is T ? referent : null;
  }

  ///Чтение кэша с allowNull: на промахе отдаёт null, а не пустышку, и намеренно
  ///ничего не сообщает — сообщает [referentIfLoaded], когда промах уже
  ///квалифицирован по строке-ссылке.
  NsgDataItem? _resolveReferentOrNull(String name) {
    assert(fieldList.fields[name] is NsgDataReferenceField,
        '!!! $typeName.$name — не ссылка на объект. У перечислений значение целое, у табличных частей — список; промаха кэша там не бывает');
    return getReferentOrNull<NsgDataItem>(name);
  }

  ///В случае ссылочного поля позвращает объект, на который ссылается данное поле. Если поле не прочитано из БД, читает его асинхронно
  ///
  ///⚠️ Это СЕТЕВОЙ вызов, и с NSG-SOFT/futbolista-tasks#1921 он наконец делает то,
  ///что обещает: до этого ветка загрузки была мертва и метод молча возвращал
  ///пустышку, ничего не запрашивая. Вместе с работой у него появилась и цена,
  ///которой раньше не было, — поэтому:
  ///
  ///* не звать из `build()` и прочих синхронных мест: результат там не дождаться,
  ///  а `Future` без `await` при обрыве связи всплывёт в
  ///  `PlatformDispatcher.onError` необработанным;
  ///* не звать в цикле по списку: это N запросов по одному объекту. Список
  ///  дочитывается `referenceList` у запроса — одним разом и на сервере;
  ///* уместен там, где ссылка нужна редко, точечно и вне списочного запроса.
  ///
  ///Для «возьму, если уже загружено» есть синхронный `getReferent` — он в сеть
  ///не ходит и не ждёт.
  Future<T> getReferentAsync<T extends NsgDataItem>(String name, {bool useCache = true}) async {
    assert(fieldValues.fields.containsKey(name));
    var field = fieldList.fields[name]!;
    assert(field is NsgDataReferenceField);
    var dataItem = await ((field as NsgDataReferenceField).getReferentAsync(this, useCache: useCache));
    return dataItem as T;
  }

  /// Универсальный метод для загрузки ссылочных полей с проверкой кэша.
  /// Собирает уникальные ID из указанного поля всех элементов списка, проверяет кэш
  /// и загружает отсутствующие элементы одним запросом.
  ///
  /// Поддерживает:
  /// - Простые ссылочные поля: "coachId"
  /// - Вложенные ссылки через точку: "teamId.clubId" (дочитает команду, затем клуб)
  /// - Табличные части: "playersTable.playerId" (соберет ссылки из строк таблицы)
  /// - Нетипизированные ссылки (NsgDataUntypedReferenceField)
  ///
  /// Пример использования:
  /// ```dart
  /// // Загрузить тренеров для списка команд турниров
  /// await NsgDataItem.loadReferencesWithCache(
  ///   tournamentTeams,
  ///   ['coachId', 'teamId.clubId'],
  /// );
  /// ```
  ///
  /// [items] - список элементов, из которых нужно извлечь ссылочные ID
  /// [fieldNames] - список имен полей для загрузки (поддерживает вложенные через точку)
  static Future<void> loadReferencesWithCache(List<NsgDataItem> items, List<String> fieldNames) async {
    if (items.isEmpty || fieldNames.isEmpty) return;

    for (var fieldName in fieldNames) {
      await _loadReferenceFieldWithCache(items, fieldName);
    }
  }

  /// Внутренний метод для загрузки одного ссылочного поля с проверкой кэша
  static Future<void> _loadReferenceFieldWithCache(List<NsgDataItem> items, String fieldName) async {
    if (items.isEmpty) return;

    var splitedName = fieldName.split('.');
    var field = NsgDataClient.client.getReferentFieldByFullPath(items[0].runtimeType, splitedName[0]);
    if (field is! NsgDataBaseReferenceField) return;

    var checkItems = <NsgDataItem>[];

    if (field is NsgDataReferenceField && field is! NsgDataUntypedReferenceField) {
      // Обычное ссылочное поле
      final idsNotInCache = <String>[];

      for (var item in items) {
        var checkedItem = field.getReferent(item, allowNull: true);
        if (checkedItem == null) {
          var fieldValue = item.getFieldValue(splitedName[0]).toString();
          if (fieldValue.isNotEmpty && !fieldValue.contains(Guid.Empty)) {
            // Проверяем кэш
            var cachedItem = NsgDataClient.client.getItemsFromCache(field.referentElementType, fieldValue, allowNull: true);
            if (cachedItem == null) {
              if (!idsNotInCache.contains(fieldValue)) {
                idsNotInCache.add(fieldValue);
              }
            } else {
              checkItems.add(cachedItem);
            }
          }
        } else {
          checkItems.add(checkedItem);
        }
      }

      // Загружаем отсутствующие элементы одним запросом
      if (idsNotInCache.isNotEmpty) {
        var request = NsgDataRequest(dataItemType: field.referentElementType);
        var cmp = NsgCompare();
        cmp.add(
          name: NsgDataClient.client.getNewObject(field.referentElementType).primaryKeyField,
          value: idsNotInCache,
          comparisonOperator: NsgComparisonOperator.inList,
        );
        var filter = NsgDataRequestParams(compare: cmp);
        var refItems = await request.requestItems(filter: filter, loadReference: []);
        checkItems.addAll(refItems);
      }
    } else if (field is NsgDataUntypedReferenceField) {
      // Нетипизированная ссылка - группируем по типам
      var sortedFields = <String, List<String>>{};

      for (var item in items) {
        var checkedItem = field.getReferent(item, allowNull: true);
        if (checkedItem == null) {
          var splittedFieldValue = item.getFieldValue(splitedName[0]).toString().split('.');

          if (splittedFieldValue.length == 2 && !splittedFieldValue[0].contains(Guid.Empty)) {
            var typeName = splittedFieldValue[1];
            var guid = splittedFieldValue[0];

            // Проверяем кэш
            try {
              var refType = NsgDataClient.client.getTypeByServerName(typeName);
              var cachedItem = NsgDataClient.client.getItemsFromCache(refType, guid, allowNull: true);
              if (cachedItem == null) {
                sortedFields.putIfAbsent(typeName, () => <String>[]);
                if (!sortedFields[typeName]!.contains(guid)) {
                  sortedFields[typeName]!.add(guid);
                }
              } else {
                checkItems.add(cachedItem);
              }
            } catch (_) {
              // Неизвестный тип - пропускаем
            }
          }
        } else {
          checkItems.add(checkedItem);
        }
      }

      // Загружаем по типам
      for (var typeName in sortedFields.keys) {
        var refList = sortedFields[typeName]!;
        if (refList.isEmpty) continue;

        var refType = NsgDataClient.client.getTypeByServerName(typeName);
        var request = NsgDataRequest(dataItemType: refType);
        var cmp = NsgCompare();
        cmp.add(name: NsgDataClient.client.getNewObject(refType).primaryKeyField, value: refList, comparisonOperator: NsgComparisonOperator.inList);
        var filter = NsgDataRequestParams(compare: cmp);
        var refItems = await request.requestItems(filter: filter, loadReference: []);
        checkItems.addAll(refItems);
      }
    } else if (field is NsgDataReferenceListField) {
      // Табличная часть - собираем элементы из строк
      for (var item in items) {
        var fieldValue = item.getFieldValue(splitedName[0]);
        if (fieldValue is List<NsgDataItem>) {
          checkItems.addAll(fieldValue);
        }
      }
    }

    // Рекурсивно обрабатываем вложенные ссылки
    if (splitedName.length > 1 && checkItems.isNotEmpty) {
      splitedName.removeAt(0);
      var nestedFieldName = splitedName.join('.');

      // Группируем по типам на случай нетипизированных ссылок
      var mapData = <Type, List<NsgDataItem>>{};
      for (var item in checkItems) {
        mapData.putIfAbsent(item.runtimeType, () => <NsgDataItem>[]);
        mapData[item.runtimeType]!.add(item);
      }

      for (var key in mapData.keys) {
        await _loadReferenceFieldWithCache(mapData[key]!, nestedFieldName);
      }
    }
  }

  // ignore: constant_identifier_names
  static const String _PRIMARY_KEY_FIELD = 'PrimaryKeyField';

  ///Возвращает значение ключегого поля (обычно Guid)
  String get primaryKeyField {
    if (paramList.params.containsKey(_PRIMARY_KEY_FIELD)) {
      return paramList.params[_PRIMARY_KEY_FIELD].toString();
    } else {
      return '';
    }
  }

  ///Устанавливает значение ключевого поля (обычно Guid)
  set primaryKeyField(String value) => paramList.params[_PRIMARY_KEY_FIELD] = value;

  ///Возвращает список всех полей ссылочных типов
  List<String> getAllReferenceFields() {
    var list = <String>[];
    for (var name in fieldValues.fields.keys) {
      var field = fieldList.fields[name];
      if (field is NsgDataReferenceField) {
        list.add(name);
      }
    }

    return list;
  }

  ///Проверяет является ли объект пустым
  ///Внимание! Проверка осуществляется только по значению ключевого поля
  ///Объект будет считалься пустым, если это значение не задано или является нулевым Guid
  bool get isEmpty {
    var guidString = id;
    return guidString == Guid.Empty || guidString.isEmpty;
  }

  ///Проверяет что объект не пустой
  ///Подробности см. в описании свойства isEmpty
  bool get isNotEmpty => !isEmpty;
  @override
  bool operator ==(Object other) => runtimeType == other.runtimeType && other is NsgDataItem && equal(other);
  bool equal(NsgDataItem other) {
    return hashCode == other.hashCode;
    // if (primaryKeyField == '') return hashCode == other.hashCode;
    // return (getFieldValue(primaryKeyField) == other.getFieldValue(primaryKeyField) && loadTime == other.loadTime);
  }

  @override
  int get hashCode {
    if (this is NsgEnum) {
      return (this as NsgEnum).value.hashCode;
    }
    if (primaryKeyField == '') return super.hashCode;
    //return (getFieldValue(primaryKeyField).toString() + loadTime.toString()).hashCode;
    return (getFieldValue(primaryKeyField).toString()).hashCode;
  }

  operator [](String name) => getFieldValue(name);
  operator []=(String name, dynamic value) => setFieldValue(name, value);

  ///Сохранение объекта в БД
  ///В случае успеха, поля текущего объекта будут заполнены полями объекта из БД
  Future post() async {
    if (storageType == NsgDataStorageType.server) {
      var p = NsgDataPost(dataItemType: runtimeType);
      p.itemsToPost = <NsgDataItem>[this];
      var newItem = await p.postItem(loadReference: NsgDataRequest.addAllReferences(runtimeType));
      if (newItem != null) {
        copyFieldValues(newItem);
        state = newItem.state;
        docState = newItem.docState;
        // newTableLogic = newItem.newTableLogic;
      }
    } else {
      await NsgLocalDb.instance.postItems([this]);
    }
  }

  ///Сохранение объектов в БД
  ///В случае успеха, поля объектов будут заполнены полями объектов из БД
  Future postItems(List<NsgDataItem> itemsToPost, {bool showProgress = false}) async {
    if (itemsToPost.isEmpty) return;
    var dataType = itemsToPost.first.runtimeType;
    if (storageType == NsgDataStorageType.server) {
      var p = NsgDataPost(dataItemType: dataType);
      p.itemsToPost = itemsToPost;
      var newItems = await p.postItems(loadReference: NsgDataRequest.addAllReferences(dataType));
      for (var item in newItems) {
        var old = itemsToPost.firstWhereOrNull((e) => e.id == item.id);
        if (old != null) {
          old.copyFieldValues(item);
          old.state = NsgDataItemState.fill;
        }
      }
    } else {
      await NsgLocalDb.instance.postItems(itemsToPost);
    }
  }

  ///Прочитать объект из БД по его идентификатору
  ///Можно использовать для обновления объекта из БД или для его дочитывания
  ///[readDetached] — отвязанное чтение (#2253): свежие значения копируются в
  ///этот объект, но кэш не трогается — другие экраны с несохранёнными правками
  ///того же id не пострадают. Если этот объект и есть кэшированный экземпляр,
  ///он тоже не затирается: метод возвращает свежий объект, не копируя значения
  ///в this. По умолчанию false: чтение мержится в кэш и в this (#1394).
  Future<NsgDataItem> getById({
    bool autoAuthorize = true,
    String tag = '',
    List<String>? loadReference,
    String function = '',
    String method = 'GET',
    bool addCount = true,
    dynamic postData,
    bool autoRepeate = false,
    int autoRepeateCount = 1000,
    FutureOr<bool> Function(Exception)? retryIf,
    FutureOr<void> Function(Exception)? onRetry,
    NsgCancelToken? cancelToken,
    bool readDetached = false,
  }) async {
    var filter = NsgDataRequestParams(readDetached: readDetached);
    filter.compare.add(name: primaryKeyField, value: id, comparisonOperator: NsgComparisonOperator.equal);
    late NsgDataItem newItem;
    if (storageType == NsgDataStorageType.server) {
      var p = NsgDataRequest(dataItemType: runtimeType);
      newItem = await p.requestItem(
        filter: filter,
        autoAuthorize: autoAuthorize,
        tag: tag,
        loadReference: loadReference,
        function: function,
        method: method,
        addCount: addCount,
        postData: postData,
        autoRepeate: autoRepeate,
        autoRepeateCount: autoRepeateCount,
        retryIf: retryIf,
        onRetry: onRetry,
        cancelToken: cancelToken,
      );
    } else {
      newItem = (await NsgLocalDb.instance.requestItems(this, filter)).first;
    }
    if (readDetached) {
      //#2253: this — тот самый кэшированный экземпляр, который могут править на
      //открытом экране. Отвязанное чтение не вправе затирать чужие правки:
      //возвращаем свежий объект, this не трогаем.
      final cached = NsgDataClient.client.getItemsFromCache(runtimeType, id, allowNull: true);
      if (cached != null && identical(cached, this)) {
        return newItem;
      }
    }
    copyFieldValues(newItem);
    state = newItem.state;
    docState = newItem.docState;
    // newTableLogic = newItem.newTableLogic;
    return this;
  }

  Future removeItem() async {
    var p = NsgDataDelete(dataItemType: runtimeType, itemsToDelete: [this]);
    await p.deleteItems();
  }

  ///Copy fields values from oldItem to this.
  ///
  /// ```dart
  /// NsgDataItem thisItem = NsgDataItem(); //Объект в который копируем
  /// NsgDataItem oldItem = NsgDataItem(); //Объект чьи поля копируем
  ///
  /// thisItem.copyFieldValues(oldItem); //Clone all item fields as is
  /// thisItem.copyFieldValues(oldItem, copyEmptyFields: false); //Clone all not empty item fields
  /// thisItem.copyFieldValues(oldItem, includeFields: [NsgDataItemGenerated.fieldNameId]); //Clone only selected fields
  /// thisItem.copyFieldValues(oldItem, excludeFields: [NsgDataItemGenerated.fieldNameId]); //Clone all fields exclude selected fields
  /// thisItem.copyFieldValues(oldItem, translateMap: {OldNsgDataItemGenerated.fieldNameId: ThisNsgDataItemGenerated.fieldNameId}); //Clone all fields, using fields map dependencies.
  ///
  /// ```
  ///For copy `only specials fields`, use `includeFields`.
  ///For `exclude` one or more fields, use `excludeFields`.
  ///For copy fields values in other NsgDataItem type obj, use `translateMap` for set fields dependensies:
  ///{oldObjKey: thisObjKey}.
  ///
  ///Поля, которые в источнике **не читались из БД** (`emptyFields`), не копируются
  ///никогда — их значения там нет, есть только `defaultValue`. Раньше они копировались,
  ///и это тихо портило данные: клон узко прочитанного объекта выглядел полным и отдавал
  ///умолчания вместо «поле не запрашивалось», а слияние узкой версии в полную затирало
  ///нормальные значения нулями (#1394).
  ///
  ///[copyEmptyFields] теперь управляет только тем, переносить ли в приёмник сам **признак**
  ///«не читалось». По умолчанию переносим — иначе приёмник молча отдаёт `defaultValue`
  ///и промах не поймать ни assert'ом, ни телеметрией. Признак ставится, лишь если в
  ///приёмнике значения ещё нет: имеющееся значение затирать нельзя.
  void copyFieldValues(
    NsgDataItem oldItem, {
    bool cloneAsCopy = false,
    List<String>? excludeFields,
    List<String>? includeFields,
    Map<String, String>? translateMap,
    bool copyEmptyFields = true,
    bool onlyMapFields = false,
  }) {
    if (onlyMapFields && translateMap != null) {
      includeFields = [];
      for (var element in translateMap.keys) {
        includeFields.add(element);
      }
    }
    //#1394: перекладывание значений - не «экрану нужно поле». Иначе одно вливание
    //полностью прочитанной карточки в объект списка запишет в нужды списка все поля.
    if (!kReleaseMode && NsgFieldUsage.collect) NsgFieldUsage.beginInternalAccess();
    try {
      _copyFieldValuesBody(oldItem, cloneAsCopy, excludeFields, includeFields, translateMap, copyEmptyFields);
    } finally {
      if (!kReleaseMode && NsgFieldUsage.collect) NsgFieldUsage.endInternalAccess();
    }
  }

  void _copyFieldValuesBody(
    NsgDataItem oldItem,
    bool cloneAsCopy,
    List<String>? excludeFields,
    List<String>? includeFields,
    Map<String, String>? translateMap,
    bool copyEmptyFields,
  ) {
    fieldList.fields.forEach((key, value) {
      if (includeFields == null || includeFields.contains(key)) {
        if ((excludeFields == null || !excludeFields.contains(key))) {
          String translateKey = key;

          if (translateMap != null) {
            var k = translateMap[key];
            if (k != null) {
              translateKey = k;
            }
          }
          if (fieldList.fields[key] is NsgDataReferenceListField) {
            //Таблицу, в которую у источника ничего не клали, не трогаем: она не
            //«пустая», а «не загруженная», и приёмник обнулять из-за неё нельзя.
            if (!oldItem.isTableLoaded(key)) return;
            var newTable = NsgDataTable(owner: this, fieldName: translateKey);
            var curTable = NsgDataTable(owner: oldItem, fieldName: key);
            //Состав строк задаёт источник, но строка с тем же id - это та же строка:
            //в ней могли быть дочитаны поля, которых в источнике нет. Поэтому берём
            //прежнюю за основу и накладываем сверху свежую - те же правила слияния,
            //что и для объектов. При cloneAsCopy сопоставлять не по чему: там строкам
            //раздаются новые id.
            //Строки без id (сервер не выдал, например вычисляемые строки истории
            //баланса в ЛК Титана) сопоставлять тоже не по чему: все они попали бы
            //в одну прежнюю строку, и на экране N раз повторилась бы последняя.
            //По той же причине прежняя строка забирается из словаря один раз.
            final previousRows = <String, NsgDataItem>{};
            if (!cloneAsCopy && isTableLoaded(translateKey)) {
              for (var row in newTable.allRows) {
                if (row.isNotEmpty) previousRows[row.id] = row;
              }
            }
            newTable.clear();
            for (var row in curTable.allRows) {
              var previous = row.isNotEmpty ? previousRows.remove(row.id) : null;
              if (previous != null) {
                previous.copyFieldValues(row);
                newTable.addRow(previous);
                continue;
              }
              var newRow = row.clone(cloneAsCopy: cloneAsCopy);
              if (cloneAsCopy) {
                newRow.copyRecordFill();
              }
              newTable.addRow(newRow);
            }
            //Пустая, но загруженная таблица тоже должна остаться загруженной:
            //addRow выше не вызывался, значит признак сам не проставится.
            fieldValues.loadedTables.add(translateKey);
          } else if (oldItem.fieldValues.emptyFields.contains(key) && !oldItem.fieldValues.fields.containsKey(key)) {
            //Поле в источнике не читалось из БД - значения нет, копировать нечего.
            //Переносим сам признак, но только если в приёмнике значения ещё нет:
            //иначе слияние узко прочитанной версии затрёт нормальные значения.
            //У прочитанного объекта «нет ни значения, ни признака» - это умолчание, которое
            //сервер не прислал. Оно известно, узкий ответ его не отменяет.
            final knownDefault = loadTime > 0 && !fieldValues.emptyFields.contains(translateKey);
            if (copyEmptyFields && !knownDefault && !fieldValues.fields.containsKey(translateKey)) {
              setFieldEmpty(translateKey);
            }
          } else {
            setFieldValue(translateKey, oldItem.getFieldValue(key));
          }
        }
      }
    });
  }

  ///Create new object with same filelds values
  ///cloneAsCopy - после копирования подменить id объектов и вызвать метод заполнения после копирования
  NsgDataItem clone({bool cloneAsCopy = false, List<String>? excludeFields}) {
    var newItem = getNewObject();
    newItem.copyFieldValues(this, cloneAsCopy: cloneAsCopy, excludeFields: excludeFields);
    newItem.loadTime = loadTime;
    newItem.state = cloneAsCopy ? NsgDataItemState.create : state;
    newItem.docState = cloneAsCopy ? NsgDataItemDocState.created : docState;
    newItem.storageType = storageType;
    // newItem.newTableLogic = newTableLogic;
    if (cloneAsCopy) {
      newItem.copyRecordFill();
      newItem.id = Guid.newGuid();
      newItem.state = NsgDataItemState.create;
      NsgDataClient.client.addItemsToCache(items: [newItem]);
    }
    return newItem;
  }

  ///Новая запись в БД
  ///По факту: создает новый Guid ключевому полю
  ///Если ключевое поле заполнено не нулевым Guid, будет сгенерирована ошибка
  void newRecord() {
    assert(id.isEmpty || id == Guid.Empty);
    setFieldValue(primaryKeyField, Guid.newGuid());
    state = NsgDataItemState.create;
    NsgDataClient.client.addItemsToCache(items: [this]);
  }

  ///Заполнение полей объекта при создании нового
  void newRecordFill() {
    id = Guid.newGuid();
  }

  ///Заполнение полей объекта при создании копии
  void copyRecordFill() {
    id = Guid.newGuid();
    state = NsgDataItemState.create;
  }

  ///Контроллер ранных, который будет использоваться по-умолчанию для подбора значений в полях ввода
  ///Может быть перекрыт. Рекомендуется использовать механизм Get.find
  NsgBaseController? get defaultController => null;

  ///Форма списка для подбора объектов по умолчанию
  ///Используется в NsgInput, если не задана явно
  String? get defaultListPage => null;

  ///Форма элемента для редактирования объектов по умолчанию
  ///Используется в NsgInput, если не задана явно
  String? get defaultEditPage => null;

  ///Список полей, по которым производится текстовый поиск при вводе строки поиска пользователем в фильтре
  ///По умолчанию, поиск идет по всем полям, за исключением нетипизированных ссылок, дат и перечислений
  ///Также из поиска исключено ключевое поле (там практически всегда Guid)
  List<String> get searchFieldList {
    var list = <String>[];
    for (var fieldName in fieldList.fields.keys) {
      var field = getField(fieldName);
      if (field.name == primaryKeyField ||
          field is NsgDataUntypedReferenceField ||
          field is NsgDataEnumReferenceField ||
          field is NsgDataDateField ||
          field is NsgDataBoolField) {
        continue;
      }
      list.add(fieldName);
    }
    return list;
  }

  ///Проверка является ли поле с именем fieldName обязательным к заполнению пользователем
  bool isFieldRequired(String fieldName) {
    return false;
  }

  ///Метод проверки правильности запорлненности всех полей объекта перед его сохранением
  ///Если не перекрыт, проверяет заполненнойсть полей, помеченных как обязательные.
  ///Поле считается пустым, если его значение равно значению по умолчанию для этого поля
  NsgValidateResult validateFieldValues({NsgBaseController? controller}) {
    var answer = NsgValidateResult();
    for (var fieldName in fieldList.fields.keys) {
      if (isFieldRequired(fieldName)) {
        final field = fieldList.fields[fieldName]!;
        final hasExplicitValue = fieldValues.fields.containsKey(fieldName) && !fieldValues.emptyFields.contains(fieldName);
        final isMissing = field is NsgDataEnumReferenceField ? !hasExplicitValue : !hasExplicitValue || fieldValues.fields[fieldName] == field.defaultValue;
        if (isMissing) {
          var fieldPresentation = fieldList.fields[fieldName]!.presentation;
          if (fieldPresentation.isEmpty) {
            fieldPresentation = fieldName;
          }
          answer.isValid = false;
          answer.fieldsWithError[fieldName] = 'Не заполнено обязательное поле $fieldPresentation';
          if (controller != null) {
            controller.fieldsWithError = answer.fieldsWithError;
          }
        }
      }
    }
    return answer;
  }

  NsgDataField? getFieldByFullPath(String fullPath) {
    var splitedPath = fullPath.split('.');
    var fieldFound = false;
    NsgDataField? foundField;
    Type type = runtimeType;
    for (var i = 0; i < splitedPath.length; i++) {
      fieldFound = false;
      if (type == NsgDataItem) {
        break;
      }
      var fieldList = NsgDataClient.client.getFieldList(type);
      if (fieldList.fields.containsKey(splitedPath[i])) {
        var field = fieldList.fields[splitedPath[i]];
        if (field is NsgDataReferenceField) {
          type = field.referentType;
          foundField = field;
          fieldFound = true;
        } else if (field is NsgDataReferenceListField) {
          type = field.referentElementType;
          fieldFound = true;
          foundField = field;
        } else {
          type = NsgDataItem;
          fieldFound = true;
          foundField = field;
        }
      }
    }
    if (fieldFound) {
      return foundField;
    } else {
      return null;
    }
  }

  ///Получить значение поля объекта в том числе, можно обращаться к полям вложенных объектов через точку
  ///Например. playerId.clubId.name
  ///Возвращает значение поля, если оно существует, если нет - возвращает null
  ///В случае, если в чепочке полей не последнее поле будет отличаться от типа NsgDataReferenceField, будет возвращен null
  dynamic getFieldValueByFullPath(String fullPath) {
    var splitedPath = fullPath.split('.');
    dynamic curObject = this;
    NsgDataField? curField;
    var foundFieldName = '';
    var foundFullPath = '';
    for (var i = 0; i < splitedPath.length; i++) {
      if (foundFullPath.isEmpty) {
        foundFullPath = splitedPath[i];
      } else {
        foundFullPath += '.${splitedPath[i]}';
      }
      if (curField == null) {
        curObject = this;
      } else {
        //getReferent вернет либо объект, либо Exception по умолчанию
        if (curField is NsgDataReferenceField) {
          curObject = curField.getReferent(curObject)!;
        } else if (curField is NsgDataReferenceListField) {
          //curObject = curField.getReferent(curObject)!;
          foundFieldName = splitedPath[i];
          //Если это табличная часть, то она должна быть последняя в списке. Иначе, придется перебирать все элементы, удовлетворяющие условию
          //Возможно, можно и для этого случая собрать все вложенные элементы, но мне кажется это излишним, лучше правильно писать запросы
          assert(i == splitedPath.length - 1, 'NsgDataReferenceListField type field can be last only');
          break;
        } else {
          throw Exception('Field $foundFullPath not found in object $this');
        }
      }
      var fieldList = curObject.fieldList;
      if (fieldList.fields.containsKey(splitedPath[i])) {
        foundFieldName = splitedPath[i];
        curField = curObject.fieldList.fields[foundFieldName];
      }
    }
    if (curField != null) {
      return curObject[foundFieldName];
    } else {
      return null;
    }
  }

  ///Сравнивает равенство значений всех полей текущего с other
  ///Используется, например, при проверке изменился лит объект в процессе редактирования.
  ///Для этого, перед началом редактирования, можно сделать копию объекта с помощью метода Clone
  bool isEqual(NsgDataItem other, {List<String>? excludeFields}) {
    bool result = false;

    for (var fieldName in fieldList.fields.keys) {
      if (excludeFields == null || !excludeFields.contains(fieldName)) {
        var field = fieldList.fields[fieldName];

        result = !(field!.compareTo(this, other) == 0);
      }

      if (result) break;
    }

    return !result;
  }

  ///Получить все объекты из БД, удовлетворящие условию
  Future<List<T>> select<T extends NsgDataItem>(
    NsgDataRequestParams filter, {
    int autoRepeateCount = 3,
    List<String>? loadReference,
    NsgCancelToken? cancelToken,
    NsgDataStorageType storageType = NsgDataStorageType.server,
  }) async {
    NsgDataRequest request = NsgDataRequest<T>(storageType: storageType);
    return (await request.requestItems(
      filter: filter,
      autoRepeate: autoRepeateCount > 0,
      autoRepeateCount: autoRepeateCount,
      loadReference: loadReference,
      cancelToken: cancelToken,
    )).cast();
  }

  ///Получить количество объектов в БД, удовлетворящие условию
  Future<int> selectCount<T extends NsgDataItem>(
    NsgDataRequestParams filter, {
    int autoRepeateCount = 3,
    NsgCancelToken? cancelToken,
    NsgDataStorageType storageType = NsgDataStorageType.server,
  }) async {
    var countFilter = filter.clone();
    countFilter.count = 0;
    NsgDataRequest request = NsgDataRequest<T>(storageType: storageType);
    request.requestItems(
      filter: countFilter,
      autoRepeate: autoRepeateCount > 0,
      autoRepeateCount: autoRepeateCount,
      loadReference: [],
      cancelToken: cancelToken,
    );
    return request.totalCount ?? 0;
  }

  ///Прочитать элемент из базы данных
  ///Чтение идет по ID
  Future<T> selectFromDb<T extends NsgDataItem>({int autoRepeateCount = 3, List<String>? referenceList, NsgCancelToken? cancelToken}) async {
    NsgDataRequest request = NsgDataRequest<T>(dataItemType: runtimeType, storageType: storageType);

    var cmp = NsgCompare();
    cmp.add(name: primaryKeyField, value: getFieldValue(primaryKeyField));
    var filterParam = NsgDataRequestParams(compare: cmp);
    filterParam.showDeletedObjects = true;
    var answer = await request.requestItem(
      filter: filterParam,
      loadReference: referenceList,
      autoRepeate: autoRepeateCount > 0,
      autoRepeateCount: autoRepeateCount,
    );
    return answer as T;
  }

  //------------------------------------------------------------
  //Базовые поля для работы с распределенными базама данных
  //------------------------------------------------------------
  /// Дата последнего локального изменения
  DateTime get lastChangeTimeLocal => DateTime(0);
  set lastChangeTimeLocal(DateTime value) {}

  /// Дата последнего изменения на сервере
  DateTime get lastChangeTimeServer => DateTime(0);
  set lastChangeTimeServer(DateTime value) {}

  /// Статус синхронизации
  SyncStatus _syncStatus = SyncStatus.none;
  // ignore: unnecessary_getters_setters
  SyncStatus get syncStatus => _syncStatus;
  set syncStatus(SyncStatus value) {
    _syncStatus = value;
  }
}

enum SyncStatus { none, syncing, changedLocally, changedOnServer }
