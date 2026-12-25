// «Недавние» не должны затирать «избранное»: loadFavorites обслуживает оба списка,
// а очищенный от негодных id результат раньше всегда записывал в избранное.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nsg_data/nsg_data.dart';

class FavPerson extends NsgDataItem {
  @override
  String get typeName => 'FavPerson';
  @override
  String get apiRequestItems => '/Api/FavPerson';
  @override
  void initialize() => addField(NsgDataStringField('id'), primaryKey: true);
  @override
  NsgDataItem getNewObject() => FavPerson();
  @override
  String get id => getFieldValue('id').toString();
  @override
  set id(String value) => setFieldValue('id', value);
}

class FavSettings extends NsgDataItem with NsgUserSettings {
  @override
  String get typeName => 'FavSettings';
  @override
  void initialize() {
    addField(NsgDataStringField('id'), primaryKey: true);
    addField(NsgDataStringField('userId'), primaryKey: false);
    addField(NsgDataStringField('name'), primaryKey: false);
    addField(NsgDataStringField('settings'), primaryKey: false);
  }

  @override
  NsgDataItem getNewObject() => FavSettings();
  @override
  String get id => getFieldValue('id').toString();
  @override
  set id(String value) => setFieldValue('id', value);
  @override
  String get userId => getFieldValue('userId').toString();
  @override
  set userId(String value) => setFieldValue('userId', value);
  @override
  String get name => getFieldValue('name').toString();
  @override
  set name(String value) => setFieldValue('name', value);
  @override
  String get settings => getFieldValue('settings').toString();
  @override
  set settings(String value) => setFieldValue('settings', value);
}

class FavSettingsController extends NsgUserSettingsController<FavSettings> {
  FavSettingsController() : super(requestOnInit: false);
  final posted = <String>[];
  @override
  Future postUserSettings(FavSettings objFavorite) async => posted.add(objFavorite.name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HttpServer server;
  const existing = {'a', 'b', 'c'};

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      // Как сервер ЛК: негодные id просто не находятся. Порядок ответа — свой.
      final found = existing.where((e) => body.contains('"$e"')).map((e) => {'id': e}).toList();
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'results': found}));
      await request.response.close();
    });
    final provider = NsgDataProvider(
      applicationName: 'test',
      firebaseToken: '',
      applicationVersion: '1.0',
      availableServers: NsgServerParams(<String, String>{}, ''),
    )..serverUri = 'http://127.0.0.1:${server.port}';
    NsgDataClient.client.registerDataItem(FavPerson(), remoteProvider: provider);
    NsgDataClient.client.registerDataItem(FavSettings(), remoteProvider: provider);
  });
  tearDownAll(() => server.close(force: true));

  Future<(NsgDataController<FavPerson>, FavSettingsController)> load(String favorites, String recent) async {
    final settings = FavSettingsController();
    settings.getFavoriteObject('FavPerson').settings = favorites;
    settings.getRecentObject('FavPerson').settings = recent;
    final controller = NsgDataController<FavPerson>(requestOnInit: false, autoRepeate: false)..userSettingsController = settings;
    await controller.getFavorites();
    return (controller, settings);
  }

  test('негодные id в недавних чистят недавние, избранное не меняется', () async {
    final (controller, settings) = await load('c', 'b,{"table_":{"flex":1}},a');
    expect(settings.getFavoriteObject('FavPerson').settings, 'c');
    expect(settings.getRecentObject('FavPerson').settings, 'b,a');
    expect(settings.posted, ['_recent_FavPerson']);
    expect(controller.recent.map((e) => e.id), ['b', 'a']);
  });

  test('негодный id в избранном чистит избранное, недавние не меняются', () async {
    final (_, settings) = await load('b,bad,a', 'c');
    expect(settings.getFavoriteObject('FavPerson').settings, 'b,a');
    expect(settings.getRecentObject('FavPerson').settings, 'c');
    expect(settings.posted, ['_favorites_FavPerson']);
  });

  test('порядок ответа сервера не считается изменением', () async {
    final (_, settings) = await load('c,a', 'c,b,a');
    expect(settings.posted, isEmpty);
  });
}
