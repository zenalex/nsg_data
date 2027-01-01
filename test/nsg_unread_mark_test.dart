// Признак «поле не читалось» и значение по умолчанию.
//
// Сервер не присылает поля со значением по умолчанию. Поэтому у прочитанного
// объекта «нет ни значения, ни признака» означает «прочитано, там умолчание».
// Узкий ответ не вправе превращать такое поле в непрочитанное.

import 'package:flutter_test/flutter_test.dart';
import 'package:nsg_data/nsg_data.dart';
import 'package:nsg_data/nsg_data_itemList.dart';

class KnownRow extends NsgDataItem {
  static const nameId = 'id';
  static const nameText = 'text';
  static const nameScore = 'score';

  @override
  String get typeName => 'KnownRow';

  @override
  void initialize() {
    addField(NsgDataStringField(nameId), primaryKey: true);
    addField(NsgDataStringField(NsgDataItem.nameOwnerId), primaryKey: false);
    addField(NsgDataStringField(nameText), primaryKey: false);
    addField(NsgDataIntField(nameScore), primaryKey: false);
  }

  @override
  NsgDataItem getNewObject() => KnownRow();

  @override
  String get id => getFieldValue(nameId).toString();
  @override
  set id(String value) => setFieldValue(nameId, value);

  @override
  String get ownerId => getFieldValue(NsgDataItem.nameOwnerId).toString();
  @override
  set ownerId(String value) => setFieldValue(NsgDataItem.nameOwnerId, value);
}

class KnownItem extends NsgDataItem {
  static const nameId = 'id';
  static const nameName = 'name';
  static const nameScore = 'score';
  static const nameLinkId = 'linkId';
  static const nameDate = 'date';
  static const nameRate = 'rate';
  static const nameRows = 'rows';

  @override
  String get typeName => 'KnownItem';

  @override
  void initialize() {
    addField(NsgDataStringField(nameId), primaryKey: true);
    addField(NsgDataStringField(nameName), primaryKey: false);
    addField(NsgDataIntField(nameScore), primaryKey: false);
    addField(NsgDataReferenceField<KnownItem>(nameLinkId), primaryKey: false);
    addField(NsgDataDateField(nameDate), primaryKey: false);
    addField(NsgDataDoubleField(nameRate), primaryKey: false);
    addField(NsgDataReferenceListField<KnownRow>(nameRows), primaryKey: false);
  }

  @override
  NsgDataItem getNewObject() => KnownItem();

  @override
  String get id => getFieldValue(nameId).toString();
  @override
  set id(String value) => setFieldValue(nameId, value);

  NsgDataTable<KnownRow> get rows => NsgDataTable<KnownRow>(owner: this, fieldName: nameRows);
}

/// Ответ сервера. Поля со значением по умолчанию сервер в json не присылает.
/// [requested] == null: читались все поля. Иначе остальные помечаются
/// непрочитанными, как это делает loadDataAndReferences.
KnownItem answer(Map<String, dynamic> json, {Set<String>? requested}) {
  final item = KnownItem()..fromJson(json);
  if (requested != null) {
    for (final name in item.fieldList.fields.keys) {
      if (name == KnownItem.nameId || name == KnownItem.nameRows || requested.contains(name)) continue;
      item.setFieldEmpty(name);
    }
  }
  return item;
}

KnownRow rowAnswer(Map<String, dynamic> json, {Set<String>? requested}) {
  final row = KnownRow()..fromJson(json);
  if (requested != null) {
    for (final name in [KnownRow.nameText, KnownRow.nameScore]) {
      if (!requested.contains(name)) row.setFieldEmpty(name);
    }
  }
  return row;
}

void main() {
  const score = KnownItem.nameScore;
  const name = KnownItem.nameName;
  const link = KnownItem.nameLinkId;
  const idA = '11111111-1111-1111-1111-111111111111';
  const idB = '22222222-2222-2222-2222-222222222222';
  const emptyId = '';

  setUpAll(() {
    final provider = NsgDataProvider(
      applicationName: 'test',
      firebaseToken: '',
      applicationVersion: '1.0',
      availableServers: NsgServerParams(<String, String>{}, ''),
      newTableLogic: true,
    );
    NsgDataClient.client.registerDataItem(KnownItem(), remoteProvider: provider);
    NsgDataClient.client.registerDataItem(KnownRow(), remoteProvider: provider);
  });

  late NsgItemList cache;
  setUp(() => cache = NsgItemList());
  KnownItem cached() => cache.getItem('M')!.dataItem as KnownItem;
  bool unread(NsgDataItem item, String field) => item.fieldValues.emptyFields.contains(field);

  group('значение по умолчанию, которое сервер не прислал, остаётся прочитанным', () {
    test('узкий ответ после полного не помечает поле непрочитанным', () {
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}));
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(unread(cached(), score), isFalse);
      expect(cached().getFieldValue(score), 0);
    });

    test('то же для пустой ссылки', () {
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}));
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(unread(cached(), link), isFalse);
      expect(cached().getFieldValue(link), emptyId);
    });

    test('запрошенное узким чтением поле переживает другое узкое чтение', () {
      cache.add(item: answer({'id': 'M'}, requested: {score}));
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(unread(cached(), score), isFalse);
      expect(unread(cached(), name), isFalse);
      expect(unread(cached(), link), isTrue, reason: 'ссылку не запрашивал никто');
    });

    test('copyFieldValues в ранее прочитанный объект ведёт себя так же', () {
      final target = answer({'id': 'M', 'name': 'Матч'});
      target.copyFieldValues(answer({'id': 'M', 'name': 'Новый'}, requested: {name}));

      expect(unread(target, score), isFalse);
      expect(target.getFieldValue(name), 'Новый');
    });
  });

  group('запись значения снимает признак «не читалось»', () {
    for (final entry in <String, Object>{
      KnownItem.nameName: 'Матч',
      KnownItem.nameScore: 2,
      KnownItem.nameDate: DateTime(2027, 1, 10),
      KnownItem.nameRate: 1.5,
      KnownItem.nameLinkId: idA,
    }.entries) {
      test('поле ${entry.key}', () {
        final item = KnownItem()..id = 'M';
        item.setFieldEmpty(entry.key);
        item.setFieldValue(entry.key, entry.value);

        expect(unread(item, entry.key), isFalse);
        expect(item.getFieldValue(entry.key), entry.value);
      });
    }
  });

  group('сброс значения на сервере', () {
    test('полный ответ без поля обнуляет прежнее значение', () {
      cache.add(item: answer({'id': 'M', 'score': 3}));
      cache.add(item: answer({'id': 'M'}));

      expect(cached().getFieldValue(score), 0);
      expect(unread(cached(), score), isFalse);
    });

    test('узкий ответ с запрошенным полем обнуляет прежнее значение', () {
      cache.add(item: answer({'id': 'M', 'score': 3}));
      cache.add(item: answer({'id': 'M'}, requested: {score}));

      expect(cached().getFieldValue(score), 0);
      expect(unread(cached(), score), isFalse);
    });

    test('узкий ответ без запроса поля оставляет прежнее значение', () {
      cache.add(item: answer({'id': 'M', 'score': 3}));
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(cached().getFieldValue(score), 3);
      expect(unread(cached(), score), isFalse);
    });
  });

  group('непрочитанное остаётся непрочитанным', () {
    test('узкое чтение первым: признак держится до настоящего чтения', () {
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));
      expect(unread(cached(), score), isTrue);

      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));
      expect(unread(cached(), score), isTrue, reason: 'повтор того же узкого чтения ничего не добавил');

      cache.add(item: answer({'id': 'M', 'name': 'Матч'}));
      expect(unread(cached(), score), isFalse, reason: 'полный ответ без поля означает ноль');
      expect(cached().getFieldValue(score), 0);
    });

    test('объект, собранный руками по id, получает признак', () {
      cache.add(item: KnownItem()..id = 'M');
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(unread(cached(), score), isTrue, reason: 'объект не читался, ноль в нём ничего не значит');
    });

    test('клон узкого объекта остаётся узким, клон полного полным', () {
      final narrow = answer({'id': 'M', 'name': 'Матч'}, requested: {name}).clone();
      expect(unread(narrow, score), isTrue);

      final full = answer({'id': 'M', 'name': 'Матч'}).clone();
      full.copyFieldValues(answer({'id': 'M', 'name': 'Матч'}, requested: {name}));
      expect(unread(full, score), isFalse);
    });
  });

  group('ссылка', () {
    test('подмена: новый id выигрывает', () {
      cache.add(item: answer({'id': 'M', 'linkId': idA}));
      cache.add(item: answer({'id': 'M', 'linkId': idB}, requested: {link}));
      expect(cached().getFieldValue(link), idB);
    });

    test('снята на сервере: запрошенная и не присланная ссылка становится пустой', () {
      cache.add(item: answer({'id': 'M', 'linkId': idA}));
      cache.add(item: answer({'id': 'M'}, requested: {link}));
      expect(cached().getFieldValue(link), emptyId);
      expect(unread(cached(), link), isFalse);
    });

    test('не запрошена: прежний id остаётся', () {
      cache.add(item: answer({'id': 'M', 'linkId': idA}));
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));
      expect(cached().getFieldValue(link), idA);
      expect(unread(cached(), link), isFalse);
    });
  });

  group('табличная часть', () {
    test('узкая строка не помечает поля прочитанной строки', () {
      final full = answer({'id': 'M'});
      full.rows.addRow(rowAnswer({'id': 'R', 'text': 'строка'}));
      cache.add(item: full);

      final narrow = answer({'id': 'M'}, requested: {});
      narrow.rows.addRow(rowAnswer({'id': 'R', 'text': 'новая'}, requested: {KnownRow.nameText}));
      cache.add(item: narrow);

      final row = cached().rows.rows.single;
      expect(row.getFieldValue(KnownRow.nameText), 'новая');
      expect(unread(row, KnownRow.nameScore), isFalse);
      expect(row.getFieldValue(KnownRow.nameScore), 0);
    });

    test('новая узкая строка остаётся узкой', () {
      final full = answer({'id': 'M'});
      full.rows.addRow(rowAnswer({'id': 'R1'}));
      cache.add(item: full);

      final narrow = answer({'id': 'M'}, requested: {});
      narrow.rows.addRow(rowAnswer({'id': 'R2', 'text': 'новая'}, requested: {KnownRow.nameText}));
      cache.add(item: narrow);

      final row = cached().rows.rows.single;
      expect(row.id, 'R2');
      expect(unread(row, KnownRow.nameScore), isTrue);
    });

    test('узкий ответ без таблицы не трогает строки и не помечает таблицу', () {
      final full = answer({'id': 'M'});
      full.rows.addRow(rowAnswer({'id': 'R'}));
      cache.add(item: full);
      cache.add(item: answer({'id': 'M', 'name': 'Матч'}, requested: {name}));

      expect(cached().rows.rows.map((r) => r.id), ['R']);
      expect(unread(cached(), KnownItem.nameRows), isFalse);
    });
  });
}
