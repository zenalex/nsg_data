import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
//import 'package:nsg_data/authorize/nsg_social_login_response.dart';
import 'package:nsg_data/nsg_data.dart';
import 'package:nsg_data/web/cross_tab_auth.dart';
import 'package:retry/retry.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'authorize/nsg_login_model.dart';
import 'authorize/nsg_login_response.dart';
import 'nsgApiPermissionException.dart';
import 'src/unauthorized_dispatch.dart';

/// Достать текст ошибки, который прислал СЕРВЕР, из тела ответа Dio.
///
/// Зачем: при ответе с кодом ошибки (400, 500, …) Dio кладёт тело в
/// `e.response.data`, а `e.error` оставляет **null**. Код, писавший
/// `e.error?.toString() ?? 'Internet connection error'`, поэтому всегда
/// показывал «нет интернета» — хотя связь была в порядке, а сервер прислал
/// конкретную причину отказа. Пользователь видел заведомо ложное сообщение
/// и не мог понять, что от него хотят (жалоба от организаторов, 04.08.2026:
/// «400 ||| Internet connection error» при регистрации команд).
///
/// Возвращает null, если сервер ничего внятного не прислал — тогда
/// вызывающий откатывается на прежний текст.
String? nsgExtractServerMessage(dynamic data) {
  if (data == null) return null;
  if (data is String) {
    final s = data.trim();
    return s.isEmpty ? null : s;
  }
  if (data is Map) {
    // Разные слои сервера отвечают по-разному, поэтому смотрим несколько ключей.
    for (final key in const ['message', 'Message', 'error', 'Error', 'error_description', 'title']) {
      final v = data[key];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
  }
  return null;
}

/// Текст 400/500 для пользователя.
/// HTML/XML (строка с «<») не показываем: остаётся [fallback], как при пустом теле.
/// Текст сервера длиннее 300 символов обрезаем; заголовок `<URL> -> Код` в этот
/// лимит не входит. 403 этот хелпер не вызывает.
/// Тексты без ответа сервера — английские и нейтральные: пакет не знает ни языка
/// приложения, ни объекта запроса. По тексту таймаута приложение глушит шум в GlitchTip.
const String nsgTimeoutUserMessage = 'Timeout while receiving or sending data';

/// 403 без читаемого тела.
const String nsgNoRightsUserMessage = 'Permission denied';

bool nsgDioTimedOut(DioException e) =>
    e.type == DioExceptionType.receiveTimeout || e.type == DioExceptionType.sendTimeout || e.type == DioExceptionType.connectionTimeout;

/// Текст отказа. «Internet connection error» — только когда ответа не было.
String nsgUserMessageForStatus(DioException e) {
  final server = nsgExtractServerMessage(e.response?.data);
  if (server != null) return server;
  final status = e.response?.statusCode;
  if (status == 403) return nsgNoRightsUserMessage;
  if (status != null) return 'Server refused the request ($status)';
  final underlying = e.error?.toString();
  if (underlying != null && underlying.trim().isNotEmpty) return underlying;
  return 'Internet connection error';
}

dynamic _decodeJsonString(String source) => jsonDecode(source);

/// JSON-тело, которое не разбирается, не должно ронять весь ответ.
///
/// Dio при `responseType: json` декодирует тело ДО проверки статуса. FormatException
/// вылетает без `response`, и 403 превращается в код 1 («ERROR 1»). Сырой текст
/// сохраняем, статус остаётся на ответе (NSG-SOFT/futbolista-tasks#4370).
class _StatusPreservingTransformer extends Transformer {
  @override
  Future<String> transformRequest(RequestOptions options) async {
    return Transformer.defaultTransformRequest(options, jsonEncode);
  }

  @override
  Future<dynamic> transformResponse(RequestOptions options, ResponseBody responseBody) async {
    if (options.responseType == ResponseType.stream) return responseBody;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in responseBody.stream) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    if (options.responseType == ResponseType.bytes) return bytes;
    if (bytes.isEmpty) return null;
    final text = utf8.decode(bytes, allowMalformed: true);
    final mime = responseBody.headers[Headers.contentTypeHeader]?.first;
    final decodeJson = options.responseType == ResponseType.json && Transformer.isJsonMimeType(mime);
    if (!decodeJson) return text;
    try {
      if (bytes.length >= 50 * 1024) {
        try {
          return await compute(_decodeJsonString, text);
        } catch (e) {
          if (e is FormatException) return text;
          return jsonDecode(text);
        }
      }
      return jsonDecode(text);
    } on FormatException {
      return text;
    }
  }
}

Dio _newDio(BaseOptions options) {
  final dio = Dio(options);
  dio.transformer = _StatusPreservingTransformer();
  return dio;
}

String nsgClientServerMessage(dynamic data, {required String fallback, bool splitTrace = false}) {
  final extracted = nsgExtractServerMessage(data);
  if (extracted == null) return fallback;
  final text = splitTrace ? extracted.split('---> ').last : extracted;
  if (text.trimLeft().startsWith('<')) return fallback;
  final header = _requestHeader.firstMatch(text);
  if (header == null) return _cut(text);
  // Адрес сокращаем отдельно: иначе длинный запрос занял бы весь экран там,
  // где сообщение показывают целиком. Вид «<URL> -> Код» остаётся.
  return '${_cut(header[1]!)}${header[2]}${_cut(text.substring(header.end))}';
}

/// `<URL запроса> -> Код` и пустая строка перед текстом сервера.
final _requestHeader = RegExp(r'^(https?://[^\r\n]*)( -> \w+(?:\r?\n){2,})');

String _cut(String text) => text.length > 300 ? text.substring(0, 300) : text;

class NsgDataProvider {
  ///Версия протокола nsg_data. Передаётся серверу в заголовке X-Nsg-Protocol-Version.
  ///Сервер без поддержки трактует отсутствие заголовка как version=0 (legacy).
  static const int protocolVersion = 1;

  ///Показать пользователю сообщение об ошибке.
  ///
  ///Слой данных не рисует UI сам: раньше здесь стоял getx.Get.snackbar с
  ///Colors.red[200] прямо в провайдере. Теперь это хук — nsg_controls
  ///подменяет его на NsgErrorWidget.showErrorByString (см. ControlOptions),
  ///а без визуального пакета сообщение просто уходит в лог.
  static Future Function(String errorMessage) showError = (errorMessage) async => debugPrint(errorMessage);

  ///Token saved after authorization
  String token = '';

  ///server uri (i.e. https://your_server.com:port)
  String serverUri = '';

  ///authorization path without serverUri (i.e. 'Api/Auth/Login')
  String authorizationApi = 'Api/Auth/Login';

  ///provider name
  String? name;

  ///application name
  ///Для проверки на сервере для избежания ошибок подключения к другому серверу
  String applicationName;

  ///Версия приложения. Проверяется на сервере для требования или рекомендации обновления
  String applicationVersion;

  /// Результат CheckVersion: 0 — сборка допустима, 1 — обновление рекомендуется,
  /// 2 — обязательно.
  /// Если не задан — прежние сообщения [messageUpdateRequired] и [messageUpdateRecommended].
  void Function(int checkResult)? onCheckVersion;

  ///Текст сообщения об ОБЯЗАТЕЛЬНОМ обновлении приложения (результат проверки версии == 2).
  ///Библиотека не знает про локализацию приложения, поэтому текст вынесен в перезаписываемое
  ///поле: приложение может присвоить сюда свою локализованную строку при инициализации.
  ///Значение по умолчанию — прежний английский текст, поэтому без настройки поведение не меняется.
  static String messageUpdateRequired = 'Application update required';

  ///Текст сообщения о РЕКОМЕНДУЕМОМ обновлении приложения (результат проверки версии == 1).
  ///См. комментарий к [messageUpdateRequired].
  static String messageUpdateRecommended = 'A newer version is available. It is recommended to update the application';

  // --- Политика проверки TLS-сертификата ---------------------------------
  //
  // До 09.2026 сетевой слой на всех не-веб платформах молча отключал проверку
  // сертификата: в трёх местах (`baseRequestList`, `_baseRequest`, `imageRequest`)
  // стоял `badCertificateCallback = (...) => true` под условием `!kIsWeb`.
  // Отладочного гарда не было, поэтому РЕЛИЗНЫЕ мобильные и десктопные сборки
  // принимали любой предъявленный сертификат — включая запросы авторизации,
  // где уходит токен. Блок добавлен коммитом 7e8e592 «Builder fix» (16.11.2022)
  // без объяснения; ни один боевой или тестовый стенд Futbolista в нём не
  // нуждается (разбор: NSG-SOFT/futbolista-tasks#2000).
  //
  // 08.09.2026 (#2000) проверку включили для всех — и на рабочих местах Windows
  // без автообновления корней (Dart сам корни не догружает) десктопные
  // приложения перестали подключаться к серверу: так сломался АРМ Титан 112
  // 0.3.7. Поэтому проверку можно ВЫКЛЮЧИТЬ флагом [verifyCertificates].
  // По умолчанию она ВКЛЮЧЕНА (решение владельца 23.09.2026): безопасное
  // поведение — для всех, а приложение, которому оно мешает (Титан 112 на
  // машинах без корня GlobalSign R46), отключает её у себя явно.
  // Включённая проверка работает с двумя послаблениями ниже.

  ///Проверять TLS-сертификат сервера.
  ///
  ///`true` по умолчанию: сертификат проверяется (защита от подмены — MITM,
  ///перехватчики; разбор NSG-SOFT/futbolista-tasks#2000).
  ///Приложение, на устройствах которого корня сервера может не быть и вшить
  ///его нельзя, отключает проверку при инициализации — осознанно, у себя:
  ///
  ///```dart
  ///NsgDataProvider.verifyCertificates = false;
  ///```
  static bool verifyCertificates = true;

  ///При включённой [verifyCertificates]: хосты, которым разрешено предъявлять непроверяемый сертификат
  ///(самоподписанный, просроченный, выписанный на другое имя).
  ///
  ///Пусто по умолчанию. Приложение со стендом на самоподписанном сертификате
  ///перечисляет здесь ИМЕННО его хосты — тогда проверка отключается точечно,
  ///а боевой адрес продолжает проверяться в том же самом релизе.
  ///Сравнение по имени хоста без учёта регистра; порт не участвует.
  ///
  ///```dart
  ///NsgDataProvider.allowBadCertificateHosts.add('stand.local');
  ///```
  static final Set<String> allowBadCertificateHosts = <String>{};

  ///При включённой [verifyCertificates]: принимать любой сертификат в ОТЛАДОЧНОЙ сборке.
  ///
  ///Сохраняет привычный режим разработки (поднял стенд — работает сразу),
  ///но в релиз это послабление не попадает: [kDebugMode] там false.
  ///Поставьте false, если проверка нужна и на отладочных сборках.
  static bool allowBadCertificateInDebug = true;

  ///Подмена признака отладочной сборки. ТОЛЬКО для тестов: под `flutter test`
  ///[kDebugMode] всегда true, и без подмены релизное поведение не проверить.
  ///null — брать настоящий [kDebugMode].
  @visibleForTesting
  static bool? debugBuildOverride;

  static bool get _isDebugBuild => debugBuildOverride ?? kDebugMode;

  ///Принять ли сертификат, НЕ прошедший штатную проверку, для хоста [host].
  ///
  ///Вызывается только когда обычная проверка уже дала отказ: `false` здесь
  ///означает «рвём соединение». При выключенной [verifyCertificates] — всегда `true`.
  @visibleForTesting
  static bool shouldAcceptBadCertificate(String host, {bool? isDebugBuild}) {
    if (!verifyCertificates) return true;
    if (allowBadCertificateHosts.contains(host.toLowerCase())) return true;
    return (isDebugBuild ?? _isDebugBuild) && allowBadCertificateInDebug;
  }

  ///HttpClient с описанной выше политикой.
  static HttpClient _createHttpClient() {
    final client = HttpClient();
    client.badCertificateCallback = (X509Certificate cert, String host, int port) => shouldAcceptBadCertificate(host);
    return client;
  }

  ///Навесить политику на адаптер dio.
  ///
  ///Один хелпер вместо трёх одинаковых копий: раньше правку приходилось бы
  ///вносить в три места, и любое пропущенное осталось бы дырой.
  ///На вебе проверку выполняет браузер — трогать нечего.
  static void applyCertificatePolicy(Dio dio) {
    if (kIsWeb) return;
    (dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = _createHttpClient;
  }

  ///Хеш схемы GeneratorConfig, под которую собран клиент.
  ///Передаётся серверу в заголовке X-Nsg-Schema-Hash как ИНФОРМАЦИОННЫЙ маркер.
  ///Сервер использует его только для логов/телеметрии — НЕ для блокировки запросов.
  ///Совместимость DTO обеспечивается толерантным чтением. Заполняется кодом nsg_generator.
  ///Пустое значение — заголовок не отправляется.
  String schemaHash;

  ///Используется ли стандартная система авторизации NSG для получения и хранения токена пользователя
  bool useNsgAuthorization = true;

  ///Если true, то будет выполнен метод connect для соединения с сервером.
  ///Может использоваться для отложенной связи с сервером
  bool allowConnect;

  ///Провайдер инициализирован. Для избежания повторной инициализации
  bool _initialized = false;

  ///Используется анонимный токен. Пользователь не авторизован на сервере
  bool isAnonymous = true;

  ///Программа работает в режиме отладки
  bool isDebug = kDebugMode;

  ///Авторизация обязательна. Если нет, работа может вестись в анонимном режиме
  bool loginRequired = true;

  ///Сохранять ли токен локально на устройстве
  bool saveToken = true;

  ///Сохранять ли токен локально на в браузере по умолчанию.
  ///Фактически определяется параметром saveToken
  bool saveTokenWebDefaultTrue = false;

  ///Время запроса sms для ограничения времени переодичности запросов
  DateTime? smsRequestedTime;

  ///Номер телефона под которым авторизовался пользователь
  String? phoneNumber;

  ///Firebase token for this device
  String firebaseToken;

  ///Функция, вызываемая при необходимости отображения окна входа
  final Future Function()? eventOpenLoginPage;

  ///Доступные сперверы
  NsgServerParams availableServers;

  ///milliseconds
  int requestDuration = 120000;
  int connectDuration = 15000;

  ///Бюджет одной попытки для служебных запросов авторизации, milliseconds.
  ///
  ///Отдельный от [requestDuration] потому, что эти вызовы стоят на критическом
  ///пути запуска: `connect` ждёт `CheckToken`/`AnonymousLogin`/`SetLocale`, и
  ///пока они не ответили, приложение не показывает вообще ничего. Ответ здесь —
  ///маленький JSON (замер на проде: 0.1-0.3 с), так что 15 с — это заведомо
  ///«сервер не ответит», а не «сервер медленный».
  ///
  ///Смысл бюджета не «сдаться быстрее», а **перестать ждать мёртвый сокет**:
  ///по таймауту `autoRepeate` открывает новое соединение, и именно это выводит
  ///из полуоткрытого TCP после смены сети. См. NSG-SOFT/futbolista-tasks#1822.
  int authRequestDuration = 15000;

  ///Бюджет одной попытки запроса авторизации.
  Duration get authRequestTimeout => Duration(milliseconds: authRequestDuration);

  /// Startup-only transport/attempt deadline, milliseconds. Ordinary data,
  /// files and interactive login retain their existing budgets.
  int authConnectDuration;
  int authConnectMaxAttempts;
  int authConnectRetryDelay;
  int _connectDepth = 0;
  bool get isConnecting => _connectDepth > 0;
  Duration get authConnectTimeout => Duration(milliseconds: authConnectDuration);

  static const _connectAuthFunctions = {'CheckToken', 'AnonymousLogin', 'SetLocale', 'GetServerTime'};

  /// A response from the server is not a transport failure, even if a wrapper
  /// also carries a network classification. Never retry authorization refusals.
  bool shouldRetryAuthConnect(Object error) {
    if (error is NsgApiException) {
      if ((error.error.code ?? 0) >= 400) return false;
      return error.isNetworkError;
    }
    return error is TimeoutException || error is SocketException;
  }

  static String defaultSecurityCode = 'security';

  String languageCode;

  bool newTableLogic;

  NsgRemoteProviderKind providerKind;
  NsgServerpodAdapter? serverpodAdapter;

  // Web-only: cross-tab token sync (stubbed on non-web)
  CrossTabAuth? _crossAuth;

  // Token change notifications for host apps
  final _tokenController = StreamController<String?>.broadcast();
  Stream<String?> get tokenChanges => _tokenController.stream;
  void Function(String?)? onTokenChanged;

  /// Применить токен, пришедший из соседней вкладки. true — состояние изменилось.
  ///
  /// ## Правило: обмен между вкладками не подменяет личность живой вкладки
  ///
  /// Разбор NSG-SOFT/futbolista-tasks#1496 (рецидив #1263). Тренер
  /// регистрировался по пригласительной ссылке, вход проходил успешно
  /// (`submit.login.done errorCode: 0`), EULA подписывалась — и сразу после
  /// `Adopting token from other tab` сервер переставал отдавать пользователя
  /// (`passportDoc.sessionUserEmpty`), а человек видел «Ошибка авторизации!».
  ///
  /// Ломает именно ЭТА ветка: сосед прислал непустой токен, и вкладка
  /// безусловно бралa его вместо своего — прямо посреди регистрации. Поэтому
  /// чужой токен принимается, только когда своей живой сессии нет.
  ///
  /// Цена гарда нулевая: [CrossTabAuth.publishToken] зовётся ТОЛЬКО из логина
  /// (`phoneLogin`, `phoneLoginPassword`, `requestSocialMethod`) — продления
  /// токена по этому каналу не рассылаются, так что блокировать нечего, кроме
  /// самого сбойного случая. Новая вкладка при этом анонимна и сессию соседа
  /// подхватывает как раньше — ради этого обмен и заведён.
  ///
  /// ## Почему пустой токен ГАСИТ вкладку, хотя это выглядит как понижение
  ///
  /// Первая версия правки (14.08) не давала чужому логауту гасить вкладку с
  /// живой сессией. Сквозной прогон в браузере показал, что это делает хуже:
  /// токен в профиле ОДИН на все вкладки, а логаут дёргает серверный
  /// `/Api/Auth/Logout` и отзывает его. Вкладка оставалась `isAnonymous = false`
  /// с мёртвым токеном — 401 на каждом запросе и без выхода из этого
  /// состояния. Прежнее поведение честнее: сеанс правда закончился, и
  /// пользователю показывают вход, а не бесконечные отказы.
  ///
  /// Развязать это по-настоящему можно только на уровне протокола (токен на
  /// вкладку либо логаут своей сессии) — здесь такой правки нет.
  @visibleForTesting
  bool applyCrossTabToken(String? incoming) {
    final hasIncoming = incoming != null && incoming.isNotEmpty;

    if (!hasIncoming) {
      if (token.isEmpty && isAnonymous) return false;
      debugPrint('[NsgDataProvider] Сосед вышел: токен общий и уже отозван, гасим сессию');
      token = '';
      isAnonymous = true;
      return true;
    }

    if (incoming == token) {
      if (!isAnonymous) return false;
      isAnonymous = false;
      return true;
    }

    if (!isAnonymous && token.isNotEmpty) {
      debugPrint('[NsgDataProvider] Чужой токен отклонён: своя сессия жива');
      return false;
    }

    debugPrint('[NsgDataProvider] Adopting token from other tab');
    token = incoming;
    isAnonymous = false;
    return true;
  }

  NsgDataProvider({
    this.name,
    required this.applicationName,
    this.serverUri = '', //https://servername.me:1234
    this.authorizationApi = 'Api/Auth',
    this.useNsgAuthorization = true,
    this.allowConnect = true,
    required this.firebaseToken,
    required this.applicationVersion,
    this.schemaHash = '',
    // NsgLoginParamsInterface Function()? widgetLoginParams,
    this.eventOpenLoginPage,
    required this.availableServers,
    this.languageCode = 'ru',
    this.newTableLogic = false,
    this.onTokenChanged,
    this.providerKind = NsgRemoteProviderKind.rest,
    this.serverpodAdapter,
    this.authConnectDuration = 5000,
    this.authConnectMaxAttempts = 3,
    this.authConnectRetryDelay = 500,
  }) : assert(authConnectDuration > 0),
       assert(authConnectMaxAttempts > 0),
       assert(authConnectRetryDelay >= 0) {
    // widgetParams = widgetLoginParams ?? () => NsgBaseController.defaultLoginParams!;
  }

  bool get usesServerpod => providerKind == NsgRemoteProviderKind.serverpod;

  void dispose() {
    _tokenController.close();
  }

  ///Initialization. Load saved token if useNsgAuthorization == true
  Future initialize() async {
    if (_initialized) return;
    await loadServerAddress();
    if (useNsgAuthorization) {
      await getCurrentServerToken();
      if (token.isEmpty) {
        //Ключ старого формата, до разделения токенов по группам серверов. Перестать
        //его читать пока нельзя: клиенты ещё пишут токен сюда (у futbolista —
        //openLoginPage на Windows и по диплинку), и такие пользователи теряли бы
        //вход на каждом старте. Выход чистит и его — см. resetCurrentServerToken.
        var prefs = await SharedPreferences.getInstance();
        if (prefs.containsKey(applicationName)) {
          token = prefs.getString(applicationName) ?? '';
        }
      }
      //Почему-то условие стояло обратное
      isAnonymous = !(token.isNotEmpty);
      // Always initialize CrossTabAuth on web for cross-tab synchronization
      if (kIsWeb) {
        debugPrint('[NsgDataProvider] Initializing CrossTabAuth for cross-tab sync');
        await _ensureCrossAuthInitialized();
        // Only request token if we don't have one
        if (token.isEmpty || isAnonymous) {
          debugPrint('[NsgDataProvider] No token, requesting from peers');
          _crossAuth?.requestTokenFromPeers();
          isAnonymous = !(token.isNotEmpty);
        } else {
          debugPrint('[NsgDataProvider] Token exists, CrossTabAuth ready for sharing');
        }
      }
      if (kIsWeb && !saveTokenWebDefaultTrue) {
        // || (!Platform.isAndroid && !Platform.isIOS)) {
        saveToken = false;
      } else {
        saveToken = true;
      }
    }
    _initialized = true;
  }

  static const String _serverName = 'SERVER_URL';

  //формируем имя хранящегося параметра
  String get paramName => '${applicationName}_$_serverName';

  ///Загрузить созраненный адрес сервера на устройстве
  ///Проверяет, если на устройстве есть сохраненный адрес и он находится в списке доступных серверов, устанавливает его текущим
  ///Иначе, не меняет текущий сервер и записывает его в качестве сохраненного
  Future loadServerAddress() async {
    var prefs = await SharedPreferences.getInstance();

    String? savedServerName;
    if (prefs.containsKey(paramName)) {
      savedServerName = prefs.getString(paramName);
    }
    //если нет сохраненного адреса или его нет в списке разрешенных серверов, используем сервер по умолчанию (currentServer)
    if (savedServerName == null || !availableServers.contains(savedServerName)) {
      savedServerName = availableServers.currentServer;
      //Созххраняем новый адрес сервера
      await prefs.setString(paramName, savedServerName);
    } else {
      //Если есть сохраненный сервер и он в списке разрешенных, устанавливаем его в качестве текущего
      availableServers.currentServer = savedServerName;
    }
    final oldServer = serverUri;
    serverUri = availableServers.currentServer;
    if (kIsWeb && oldServer != serverUri) {
      debugPrint('[NsgDataProvider] serverUri changed: old=$oldServer new=$serverUri → reinit CrossTabAuth');
      await reinitCrossTabAuthIfNeeded();
    }
  }

  ///Установитт новый адрес сервера и сохранить его в начтройках устройства
  Future saveServerAddress(String serverAddress) async {
    var prefs = await SharedPreferences.getInstance();

    await prefs.setString(paramName, serverAddress);
  }

  ///Ключ, под которым на устройстве хранится токен текущего сервера.
  ///
  ///Токен общий для всех адресов одной группы серверов (main/test), поэтому ключ
  ///строится по имени группы, а не по адресу. Чтение, запись и сброс берут ключ
  ///только отсюда: сброс, собиравший его сам по адресу сервера, с 8748f77
  ///(01.2025) удалял ключ, которого никто не писал, — выход не забывал токен.
  String get _currentServerTokenKey => '${paramName}_${availableServers.groupNameByAddress(availableServers.currentServer)}';

  ///Прочитать сохраненный токен для текущего сервера
  Future getCurrentServerToken() async {
    var tokenName = _currentServerTokenKey;
    var prefs = await SharedPreferences.getInstance();
    token = '';
    if (prefs.containsKey(tokenName)) {
      token = prefs.getString(tokenName) ?? '';
      isAnonymous = token.isEmpty;
    }
  }

  ///Сохранить токен для текущего сервера
  Future saveCurrentServerToken() async {
    var prefs = await SharedPreferences.getInstance();
    if (token.isEmpty) return;
    await prefs.setString(_currentServerTokenKey, token);
  }

  ///Удалить сохранённый токен текущего сервера (например, при logout).
  ///
  ///Удаляет безусловно, не глядя на [token] в памяти: сохранённое на устройстве от
  ///него не зависит. Прежняя проверка `token.isEmpty` стояла после await, а logout
  ///и resetUserToken звали сброс без await и тут же чистили token — проверка видела
  ///пустую строку и выходила, ничего не удалив.
  ///
  ///Удаляет и ключ старого формата [applicationName]: [initialize] читает его
  ///запасным, когда ключа группы нет, а клиенты до сих пор умеют в него писать.
  ///Без этого токен «воскресал» на следующем старте через запасной путь.
  Future resetCurrentServerToken() async {
    var tokenName = _currentServerTokenKey;
    var prefs = await SharedPreferences.getInstance();
    await prefs.remove(tokenName);
    await prefs.remove(applicationName);
  }

  ///Установить адрес сервера по имени (admin/test)
  Future setServerByName(String name) async {
    var newAddress = '';
    availableServers.serverGroups.forEach((key, value) {
      if (value == name) {
        newAddress = key;
      }
    });
    assert(newAddress.isNotEmpty, 'server group $name not found');
    saveServerAddress(newAddress);
  }

  Future<dynamic> baseRequestList({
    final String? function,
    final Map<String, dynamic>? params,
    final dynamic postData,
    final Map<String, String?>? headers,
    final String? url,
    //сделать настраиваемым параметром
    //final int timeout = timeout,
    final String method = 'GET',
    final NsgCancelToken? cancelToken,
    FutureOr<void> Function(Exception)? onRetry,
  }) async {
    final effectiveCancelToken = cancelToken ?? NsgCancelToken.current;
    effectiveCancelToken?.throwIfCancelled();
    final dio = _newDio(
      BaseOptions(
        headers: headers,
        method: method,
        responseType: ResponseType.json,
        contentType: 'application/json',
        connectTimeout: Duration(milliseconds: connectDuration),
        receiveTimeout: Duration(milliseconds: requestDuration),
      ),
    );

    //Response<List<dynamic>> response;
    late Response<dynamic> response;

    try {
      applyCertificatePolicy(dio);

      //Для отладки рассчитаем время выполнения функции
      var counter = NsgDurationCounter();
      if (isDebug) {
        debugPrint('baseRequestList, function=$function');
      }

      //сделать генерацию метода запроса GET/POST
      var method2 = 'POST';
      var dioCancelToken = effectiveCancelToken?.dioCancelToken;
      if (method2 == 'GET') {
        response = await dio.get(url!, queryParameters: params, cancelToken: dioCancelToken);
      } else if (method2 == 'POST') {
        response = await dio.post(url!, queryParameters: params, data: postData, cancelToken: dioCancelToken);
      }
      effectiveCancelToken?.throwIfCancelled();
      NsgRequestOutcome.notify(
        url: url,
        function: function,
        statusCode: response.statusCode,
      );
      if (isDebug) {
        counter.difStart(paramName: 'baseRequestList, function=$function. ', criticalDuration: 1500);
      }
      return response.data;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel || (effectiveCancelToken?.isCancelled ?? false)) {
        throw const NsgOperationCancelled();
      }
      NsgRequestOutcome.notifyDio(e, url: url, function: function);
      // Тип и статус, как в _baseRequest. Текст e.error — это HttpException
      // с полным uri, а в query этого метода лежат params. debugPrint жив в релизе.
      debugPrint('dio error. function: $function, type: ${e.type}, status: ${e.response?.statusCode}');
      if (e.response?.statusCode == 400) {
        //400 - Сервер отказался предоставлять данные. Повторять запрос бессмыслено.
        // Тело бывает строкой (прокси, HTML), не только JSON-объектом: data['message'] тогда падает.
        throw NsgApiException(
          NsgApiError(
            code: 400,
            message: nsgClientServerMessage(e.response?.data, fallback: 'Error with Empty server response'),
            errorType: e.type,
          ),
        );
      }
      if (e.response?.statusCode == 401) {
        final ex = NsgApiException(NsgApiError(code: 401, message: 'Authorization error', errorType: e.type));
        // #176: 401 истёкшей сессии обязан дойти до обработчика и тогда, когда
        // вызывающий его не ловит. На вебе необработанное исключение уходит в
        // window.onerror мимо любого дартового хука — перехватить его выше по
        // стеку нельзя. Хук NsgApiException.onSessionExpired по умолчанию не
        // задан — тогда ничего не меняется. Подробности — NsgUnauthorizedDispatch.
        NsgUnauthorizedDispatch.route(ex, sentToken: headers?['Authorization'] ?? '', currentToken: token, isAnonymous: isAnonymous);
        throw ex;
      }
      if (e.response?.statusCode == 409) {
        // 409 Conflict - объект временно недоступен для записи (edit-lock на сервере).
        // Повтор запроса осмыслен; верхний слой может решить ретраить.
        String? msg;
        String? serverCode;
        int? retryAfterMs;
        final data = e.response?.data;
        if (data is Map) {
          if (data['message'] is String) msg = data['message'] as String;
          if (data['code'] is String) serverCode = data['code'] as String;
          if (data['retryAfterMs'] is int) {
            retryAfterMs = data['retryAfterMs'] as int;
          } else if (data['retryAfterMs'] is num) {
            retryAfterMs = (data['retryAfterMs'] as num).toInt();
          }
        }
        throw NsgApiException(
          NsgApiError(code: 409, message: msg ?? 'Объект временно недоступен', errorType: e.type, serverCode: serverCode, retryAfterMs: retryAfterMs),
        );
      }
      if (e.response?.statusCode == 403) {
        // 403 Forbidden — отказ по правам (каноничный код после серверного fix).
        // Backward compat: старый сервер возвращал 500 + текстовый маркер (блок ниже).
        //
        // Тело от NsgServerExceptionHandler — JSON-объект вида {message, code,
        // field, ...}, а не строка. Через toString() он уезжал пользователю
        // дампом Map ({message: ..., code: ...}) прямо в friendlyMessage,
        // который показывается в snackbar/диалоге. Достаём message тем же
        // хелпером, что и остальные ветки.
        final body = nsgExtractServerMessage(e.response?.data) ?? nsgNoRightsUserMessage;
        throw NsgApiPermissionException(
          error: NsgApiError(code: 403, message: body, errorType: e.type),
          friendlyMessage: body,
        );
      }
      if (e.response?.statusCode == 500) {
        // Строковое тело не индексируем. Хвост после '---> ' сохраняется.
        // HTML и текст длиннее 300 символов пользователю не отдаём.
        // Маркер прав ищем в полном хвосте, до замены HTML и обрезки.
        final raw500 = (nsgExtractServerMessage(e.response?.data) ?? 'ERROR 500').split('---> ').last;
        final msg = nsgClientServerMessage(e.response?.data, fallback: 'ERROR 500', splitTrace: true);
        // Backward compat: пока сервер не перешёл на 403, ловим по тексту.
        // Через 1-2 релиза после серверного fix этот блок можно убрать.
        final msgLower = raw500.toLowerCase();
        if (msgLower.contains('не хватает прав') || msgLower.contains('not enough rights') || msgLower.contains('insufficient permissions')) {
          throw NsgApiPermissionException(
            error: NsgApiError(code: 500, message: msg, errorType: e.type),
            friendlyMessage: msg,
          );
        }
        throw NsgApiException(NsgApiError(code: 500, message: msg, errorType: e.type));
      } else if (nsgDioTimedOut(e)) {
        throw NsgApiException(NsgApiError(code: 2, message: nsgTimeoutUserMessage, errorType: e.type));
      } else {
        throw NsgApiException(
          NsgApiError(
            // A response means the transport worked: preserve the server's HTTP
            // status so callers can distinguish throttling/business responses
            // from a real connection failure.
            code: e.response?.statusCode ?? 1,
            message: nsgUserMessageForStatus(e),
            errorType: e.type,
          ),
        );
      }
    } catch (e) {
      if (e is NsgOperationCancelled) rethrow;
      NsgRequestOutcome.notify(url: url, function: function, error: e);
      debugPrint('network error. function: $function, type: ${e.runtimeType}');
      return NsgApiException(NsgApiError(code: 0, message: '$e'));
    } finally {
      if (effectiveCancelToken?.isCancelled ?? false) dio.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> baseRequest({
    final String? function,
    final Map<String, dynamic>? params,
    final Map<String, String?>? headers,
    final String? url,
    final Duration? timeout,
    //final int timeout = 15000,
    final String method = 'GET',
    bool autoRepeate = false,
    int autoRepeateCount = 1000,
    int maxRepeateDelay = 5,
    FutureOr<bool> Function(Exception)? retryIf,
    FutureOr<void> Function(Exception)? onRetry,
  }) async {
    final startupAuth = isConnecting && _connectAuthFunctions.contains(function);
    final effectiveTimeout = startupAuth && (timeout == null || timeout > authConnectTimeout) ? authConnectTimeout : timeout;
    if (autoRepeate) {
      final r = RetryOptions(
        maxAttempts: startupAuth && autoRepeateCount > authConnectMaxAttempts ? authConnectMaxAttempts : autoRepeateCount,
        maxDelay: startupAuth ? Duration(milliseconds: authConnectRetryDelay) : Duration(seconds: maxRepeateDelay),
        delayFactor: startupAuth ? Duration(milliseconds: authConnectRetryDelay) : const Duration(milliseconds: 200),
        randomizationFactor: startupAuth ? 0 : 0.25,
      );
      return await r.retry(
        () => _baseRequest(
          function: function,
          params: params,
          headers: headers,
          url: url,
          timeout: effectiveTimeout,
          attemptBudget: startupAuth ? effectiveTimeout : null,
          method: method,
        ),
        retryIf: NsgCancelToken.current == null
          ? (startupAuth ? (e) async => shouldRetryAuthConnect(e) && (retryIf == null || await retryIf(e)) : retryIf)
          : (e) async {
          if (e is NsgOperationCancelled) return false;
          return startupAuth
              ? shouldRetryAuthConnect(e) && (retryIf == null || await retryIf(e))
              : retryIf == null || await retryIf(e);
        },
        onRetry: onRetry,
      );
      // onRetry: (error) => _updateStatusError(error.toString()));
    } else {
      return await _baseRequest(
        function: function,
        params: params,
        headers: headers,
        url: url,
        timeout: effectiveTimeout,
        attemptBudget: startupAuth ? effectiveTimeout : null,
        method: method,
      );
    }
  }

  /// Путь для отладочной строки. Query, fragment и user-info в лог не входят.
  static String _logRequestPath(String? url) {
    if (url == null || url.isEmpty) return '';
    return Uri.tryParse(url)?.path ?? '';
  }

  Future<Map<String, dynamic>?> _baseRequest({
    final String? function,
    final Map<String, dynamic>? params,
    final Map<String, String?>? headers,
    final String? url,
    final Duration? timeout,
    final Duration? attemptBudget,
    final String method = 'GET',
  }) async {
    final scopeToken = NsgCancelToken.current;
    scopeToken?.throwIfCancelled();
    final dio = _newDio(
      BaseOptions(
        headers: headers,
        method: method,
        responseType: ResponseType.json,
        contentType: 'application/json',
        // У dio `null` означает «ждать без ограничения» — а `timeout` не
        // передавал НИ ОДИН вызов, так что запрос авторизации к серверу,
        // который принял соединение и не ответил, висел, пока ОС не порвёт
        // сокет: замерено до 3005 с (NSG-SOFT/futbolista-tasks#1822). Повтора
        // при этом не происходило ни разу — `RetryOptions` повторяет по
        // исключению, а зависший future его не бросает.
        // Умолчание берём из тех же полей, что и `baseRequestList`.
        connectTimeout: timeout ?? Duration(milliseconds: connectDuration),
        receiveTimeout: timeout ?? Duration(milliseconds: requestDuration),
      ),
    );

    late Response<Map<String, dynamic>> response;
    final cancelToken = attemptBudget == null ? scopeToken?.dioCancelToken : CancelToken();
    var finished = false;
    if (attemptBudget != null && scopeToken != null) {
      unawaited(scopeToken.dioCancelToken.whenCancel.then((_) {
        if (!finished) cancelToken?.cancel();
      }));
    }
    var deadlineExpired = false;
    final deadline = attemptBudget == null
        ? null
        : Timer(attemptBudget, () {
            deadlineExpired = true;
            cancelToken!.cancel('Startup authentication attempt deadline');
          });

    try {
      applyCertificatePolicy(dio);
      // function и путь, и только в debug. Query, params и тела не печатаем:
      // в них пароль, код входа и newPassword, а debugPrint жив и в релизе.
      if (kDebugMode) {
        debugPrint('BASE REQUEST: function=$function path=${_logRequestPath(url)}');
      }
      if (method == 'GET') {
        response = await dio.get(url!, queryParameters: params, cancelToken: cancelToken);
      } else if (method == 'POST') {
        response = await dio.post(url!, data: params, cancelToken: cancelToken);
      }
      scopeToken?.throwIfCancelled();
      // if (isDebug) {
      //   print('HTTP STATUS: ${response.statusCode}');
      //   print(response.data);
      // }
      NsgRequestOutcome.notify(url: url, function: function, statusCode: response.statusCode);
      var curData = response.data;
      return curData;
    } on DioException catch (e) {
      if (scopeToken?.isCancelled ?? false) throw const NsgOperationCancelled();
      final failure = deadlineExpired
          ? DioException(
              requestOptions: e.requestOptions,
              type: DioExceptionType.receiveTimeout,
              error: TimeoutException('Startup authentication attempt deadline', attemptBudget),
            )
          : e;
      NsgRequestOutcome.notifyDio(failure, url: url, function: function);
      debugPrint('dio error. function: $function, type: ${e.type}, status: ${e.response?.statusCode}');
      if (nsgDioTimedOut(failure)) {
        throw NsgApiException(NsgApiError(code: 2, message: nsgTimeoutUserMessage, errorType: failure.type));
      }
      throw NsgApiException(
        NsgApiError(
          code: e.response?.statusCode,
          // Сначала — то, что сказал сервер; 'нет интернета' только если он молчит.
          message: nsgUserMessageForStatus(e),
          errorType: deadlineExpired ? DioExceptionType.receiveTimeout : e.type,
        ),
      );
    } catch (e) {
      if (e is NsgOperationCancelled) rethrow;
      NsgRequestOutcome.notify(url: url, function: function, error: e);
      debugPrint('network error. function: $function, type: ${e.runtimeType}');
      throw NsgApiException(NsgApiError(code: 0, message: '$e'));
    } finally {
      finished = true;
      deadline?.cancel();
      if (attemptBudget != null || scopeToken != null) dio.close(force: true);
    }
  }

  ///Загрузить изображение с сервера как сырые байты.
  ///
  ///Возвращает именно Uint8List, а не виджет Image: собрать из байтов
  ///Image.memory — дело визуального слоя (см. nsg_login).
  Future<Uint8List> imageRequest({
    final String? function,
    final Map<String, dynamic>? params,
    final Map<String, String?>? headers,
    final String? url,
    //final int timeout = 15000,
    final bool debug = false,
    final String method = 'GET',
  }) async {
    final dio = _newDio(
      BaseOptions(
        headers: headers,
        method: method,
        responseType: ResponseType.json,
        contentType: 'application/json',
        connectTimeout: Duration(milliseconds: connectDuration),
        receiveTimeout: Duration(milliseconds: requestDuration),
      ),
    );

    late Response<Uint8List> response;

    try {
      applyCertificatePolicy(dio);
      if (method == 'GET') {
        response = await dio.get<Uint8List>(
          url!,
          queryParameters: params,
          options: Options(responseType: ResponseType.bytes),
        );
      } else if (method == 'POST') {
        response = await dio.post<Uint8List>(
          url!,
          data: params,
          options: Options(responseType: ResponseType.bytes),
        );
      }
      NsgRequestOutcome.notify(url: url, function: function, statusCode: response.statusCode);
      if (debug) {
        debugPrint('HTTP STATUS: ${response.statusCode}');
        //print(response.data);
      }

      return response.data!;
    } on DioException catch (e) {
      NsgRequestOutcome.notifyDio(e, url: url, function: function);
      debugPrint('dio error. function: $function, error: ${e.error ?? ''}');
      if (nsgDioTimedOut(e)) {
        throw NsgApiException(NsgApiError(code: 2, message: nsgTimeoutUserMessage, errorType: e.type));
      }
      throw NsgApiException(
        NsgApiError(
          code: e.response?.statusCode ?? 1,
          message: nsgUserMessageForStatus(e),
          errorType: e.type,
        ),
      );
    } catch (e) {
      NsgRequestOutcome.notify(url: url, function: function, error: e);
      debugPrint('network error. function: $function, error: $e');
      throw NsgApiException(NsgApiError(code: 0, message: '$e'));
    }
  }

  Future<bool> internetConnected() async {
    return true;
    //return await Connectivity().checkConnectivity() != ConnectivityResult.none;
  }

  ///Запросить список актуальных серверов приложения с управляющего сервера
  ///Если список удалось получить - он со=храняется в availableServers, а рекомендованный проставится текущим
  ///Если управляющих серверов указано несколько, запрашиваем сразу по всем для ускорения получения ответа и решения проблемы с неработающими серверами
  Future selectApplicationServer() async {
    if (availableServers.controlServers.isEmpty) {
      return;
    }
  }

  // ///Запрос адреса сервера приложения
  // ///Формат запроса 185.65.105.51/AppConnection?appName=App2&clientVersion=1.0&country=US&serverType=release
  // Future<String> _requestAppServer(String controlServerAddress, String serverType) async {
  //   String url = Uri.parse(controlServerAddress).resolve("AppConnection").toString();

  //   var params = <String, dynamic>{};
  //   params['appName'] = applicationName;
  //   params['clientVersion'] = applicationVersion;
  //   params['country'] = 'me';
  //   params['serverType'] = serverType;
  //   try {
  //     var response = await (baseRequest(
  //       function: 'AppConnection',
  //       headers: getAuthorizationHeader(),
  //       url: url,
  //       method: 'GET',
  //       params: params,
  //       autoRepeate: true,
  //       autoRepeateCount: 1000,
  //       onRetry: null,
  //     ));
  //     return response.toString();
  //   } on NsgApiException catch (e) {
  //     if (e.error.code == 404) {
  //       return '';
  //     }
  //   }
  //   return '';
  // }

  ///Connect to server
  ///If error will be occured, NsgApiException will be generated
  Future connect(NsgBaseController controller) async {
    _connectDepth++;
    try {
      return await _connect(controller);
    } finally {
      _connectDepth--;
    }
  }

  Future _connect(NsgBaseController controller) async {
    if (!_initialized) await initialize();
    var onRetry = controller.onRetry;

    if (useNsgAuthorization && allowConnect && serverUri.isNotEmpty) {
      // Ensure cross-tab sync is ready (web) and we can respond if we have a token
      if (kIsWeb) {
        debugPrint('[NsgDataProvider] Connecting to server, ensuring CrossTabAuth is ready');
        await _ensureCrossAuthInitialized();
        // If we still have no token, ask neighbors again
        if (token.isEmpty) {
          debugPrint('[NsgDataProvider] No token after connect, requesting from peers');
          _crossAuth?.requestTokenFromPeers();
        } else {
          debugPrint('[NsgDataProvider] Token exists after connect: length=${token.length}');
        }
      }
      // Проверка версии информационная и НЕ должна блокировать старт. Раньше она
      // была await ПЕРЕД loadProviderData и на дёрганом сервере (обрывы соединения)
      // ретраилась (autoRepeate), держа сплеш «вечно». Гоняем её в фоне, fail-fast;
      // сообщение об обновлении показываем, когда/если ответ придёт. Сетевой сбой
      // проглатываем — старт продолжается без задержки.
      unawaited(
        _checkVersion(onRetry)
            .then((checkResult) {
              final handler = onCheckVersion;
              if (handler != null) {
                handler(checkResult);
                return;
              }
              if (checkResult == 2) {
                NsgBaseController.showErrorByString(messageUpdateRequired);
                //сменить на диалог и запретить работу при наличии обязательного обновления
              } else if (checkResult == 1) {
                NsgBaseController.showErrorByString(messageUpdateRecommended);
              }
            })
            .catchError((Object _) {}),
      );
      if (token == '') {
        await _anonymousLogin(onRetry);
      } else {
        try {
          var result = await _checkToken(onRetry);
          if (!result) {
            debugPrint('CheckToken - Сервер отверг токен');
            await _anonymousLogin(onRetry);
          }
        } on NsgApiException catch (e) {
          if (e.error.code == 401) {
            await _anonymousLogin(onRetry);
          } else if (e.error.errorType == null) {
          } else {
            rethrow;
          }
          // await _anonymousLogin(onRetry); // (Кирилл 27.01.2026) получение анонимного токена при любой ошибке (нужно выполнять только при 401, а не любой технической информации)
        }
      }
      await setLocale(languageCode: languageCode);
    }

    if (useNsgAuthorization && allowConnect && isAnonymous && loginRequired && serverUri.isNotEmpty) {
      await openLoginPage().then((value) => controller.loadProviderData());
    } else {
      await controller.loadProviderData();
    }
  }

  ///Капча с сервера в виде сырых байтов PNG/JPEG.
  Future<Uint8List> getCaptcha() async {
    var response = await imageRequest(
      debug: isDebug,
      function: 'GetCaptcha',
      url: '$serverUri/$authorizationApi/GetCaptcha',
      method: 'GET',
      headers: getAuthorizationHeader(),
    );

    return response;
  }

  Future<NsgLoginResponse> phoneLoginRequestSMS({
    required String phoneNumber,
    required String securityCode,
    NsgLoginType? loginType,
    required String firebaseToken,
  }) async {
    this.phoneNumber = phoneNumber;
    var login = NsgLoginModel();
    login.phoneNumber = phoneNumber;
    if (loginType != null) login.loginType = loginType;
    if (securityCode == '') {
      login.register = true;
    }
    login.securityCode = securityCode == '' ? defaultSecurityCode : securityCode;
    login.firebaseToken = firebaseToken;
    var s = login.toJson();
    Map<String, dynamic>? response;
    //await nsgFutureProgressAndException(func: () async {
    response = await (baseRequest(
      function: 'PhoneLoginRequestSMS',
      headers: getAuthorizationHeader(),
      url: '$serverUri/$authorizationApi/PhoneLoginRequestSMS',
      method: 'POST',
      params: s,
    ));
    //}
    //);

    var loginResponse = NsgLoginResponse.fromJson(response);
    if (loginResponse.errorCode == 0) {
      smsRequestedTime = DateTime.now();
    }
    return loginResponse;
  }

  ///Регистрация нового пользователя/восстановление пароля по e-mail или вход по паролю
  ///Опраделяется наличием или отсутствием securityCode
  ///В последнем случае, пользователю будет отправлен код верификации для дальнейшего использования в phoneLogin
  Future<NsgLoginResponse> phoneLoginPassword({required String phoneNumber, required String securityCode, NsgLoginType? loginType}) async {
    this.phoneNumber = phoneNumber;
    var login = NsgLoginModel();
    login.phoneNumber = phoneNumber;
    if (loginType != null) login.loginType = loginType;
    //Если securityCode пустой, то это регистрация пользователя/восстановление пароля
    //Такая "хитрая" система сделана для совместимости со старыми версиями приложения
    //и со временем может быть заменена на раздельные функции или на новую систему авторизации
    if (securityCode == '') {
      login.register = true;
    }
    //Если securityCode не задан, заполняем его специальной фразой.
    //По всей видимости, для проверки ее на стороне сервера
    //Скорее всего, смысла в этом нет, оставлено для совместимости
    login.securityCode = securityCode == '' ? defaultSecurityCode : securityCode;
    var s = login.toJson();

    var response = await (baseRequest(
      function: 'PhoneLoginRequestSMS',
      headers: getAuthorizationHeader(),
      url: '$serverUri/$authorizationApi/PhoneLoginRequestSMS',
      method: 'POST',
      params: s,
    ));

    var loginResponse = NsgLoginResponse.fromJson(response);
    if (loginResponse.errorCode == 0) {
      token = loginResponse.token;
      isAnonymous = loginResponse.isAnonymous;
      if (!isAnonymous && saveToken) {
        // var _prefs = await SharedPreferences.getInstance();
        // await _prefs.setString(applicationName, token!);
        await saveCurrentServerToken();
      }
      // Share new token to other tabs
      if (!isAnonymous && token.isNotEmpty) {
        debugPrint('[NsgDataProvider] Publishing token to other tabs, isAnonymous: $isAnonymous, token length: ${token.length}');
        _crossAuth?.publishToken(token);
      } else {
        debugPrint('[NsgDataProvider] Skipping token publish - isAnonymous: $isAnonymous, token: ${'length=${token.length}'}');
      }
      _notifyTokenChanged();
    }
    return loginResponse;
  }

  ///Вход по телефону или e-mail с проверкой по полученному ранее securityCode
  ///phoneNumber - телефон или e-mail пользователя, на который был оправлен проверочный код
  ///(запрошенному ранее, например, функцией phoneLoginPassword)
  ///Параметр register опредлеляет просто вход по телефону/почте (false) или установку нового пароля пользователя (true)
  Future<NsgLoginResponse> phoneLogin({required String phoneNumber, required String securityCode, bool? register, String? newPassword}) async {
    this.phoneNumber = phoneNumber;
    var login = NsgLoginModel();
    login.phoneNumber = phoneNumber;
    login.securityCode = securityCode;
    login.register = register ?? false;
    login.newPassword = newPassword;
    var s = login.toJson();

    try {
      var response = await (baseRequest(
        function: 'PhoneLogin',
        headers: getAuthorizationHeader(),
        url: '$serverUri/$authorizationApi/PhoneLogin',
        method: 'POST',
        params: s,
      ));

      var loginResponse = NsgLoginResponse.fromJson(response);
      if (loginResponse.errorCode == 0) {
        token = loginResponse.token;
        isAnonymous = loginResponse.isAnonymous;
      }
      if (!isAnonymous && saveToken) {
        saveCurrentServerToken();
        // var _prefs = await SharedPreferences.getInstance();
        // await _prefs.setString(applicationName, token!);
      }
      if (!isAnonymous && token.isNotEmpty) {
        _crossAuth?.publishToken(token);
      }
      _notifyTokenChanged();

      return loginResponse;
    } catch (e) {
      showError('An error occurred. Please try again.');
    }
    return NsgLoginResponse(isError: true, errorCode: 500);
  }

  Future<NsgLoginResponse> requestSocialMethod({String? function, required String methodName, Map<String, dynamic>? params}) async {
    try {
      var response = await (baseRequest(
        function: function,
        headers: getAuthorizationHeader(),
        url: '$serverUri/$authorizationApi/$methodName',
        method: 'POST',
        params: params,
      ));

      var loginResponse = NsgLoginResponse.fromJson(response);
      if (loginResponse.errorCode == 0) {
        token = loginResponse.token;
        isAnonymous = loginResponse.isAnonymous;
      }
      // if (!isAnonymous && saveToken) {
      if (!isAnonymous) {
        saveCurrentServerToken();
      }
      if (!isAnonymous && token.isNotEmpty) {
        _crossAuth?.publishToken(token);
      }
      _notifyTokenChanged();

      return loginResponse;
    } on NsgApiException catch (e) {
      // Отдаём НАСТОЯЩИЙ код и текст сервера.
      //
      // Раньше здесь стоял литерал `errorCode: 500` и пустое сообщение. Из-за
      // этого вызывающая сторона не могла отличить осознанный отказ сервера от
      // обрыва связи и показывала выдуманный текст: в трекер приезжало
      // «Authorization request failed (PhoneLoginRequestGoogle, errorCode 500)»,
      // тогда как сервер отвечал 403 с внятным объяснением, почему вход этим
      // способом недоступен, а в другом случае вообще ничего не отвечал —
      // соединение рвалось по таймауту. Обе причины выглядели одинаково.
      //
      // `code == null` бывает у сетевых ошибок Dio: сервер не ответил, значит
      // серверного кода нет. Ставим 0 — «код неизвестен», а не 500, потому что
      // 500 означает «сервер ответил ошибкой», и это ложь.
      debugPrint('requestSocialMethod error: code=${e.error.code} type=${e.error.errorType}');
      return NsgLoginResponse(isError: true, errorCode: e.error.code ?? 0, errorMessage: e.error.message ?? '');
    } catch (e) {
      debugPrint('requestSocialMethod error: type=${e.runtimeType}');
      return NsgLoginResponse(isError: true, errorCode: 0, errorMessage: e.toString());
    }
  }

  // Future<NsgLoginResponse> requestVK() async {
  //   var login = NsgLoginModel();

  //   try {
  //     var response = await (baseRequest(
  //       function: 'RequestVK',
  //       headers: getAuthorizationHeader(),
  //       url: '$serverUri/$authorizationApi/PhoneLoginRequestVK',
  //       method: 'POST',
  //       params: login.toJson(),
  //     ));

  //     var loginResponse = NsgLoginResponse.fromJson(response);
  //     if (loginResponse.errorCode == 0) {
  //       token = loginResponse.token;
  //       isAnonymous = loginResponse.isAnonymous;
  //     }
  //     // if (!isAnonymous && saveToken) {
  //     if (!isAnonymous) {
  //       saveCurrentServerToken();
  //     }
  //     if (!isAnonymous && token != null && token!.isNotEmpty) {
  //       _crossAuth?.publishToken(token!);
  //     }
  //     _notifyTokenChanged();

  //     return loginResponse;
  //   } catch (e) {
  //     getx.Get.snackbar(
  //       'ERROR',
  //       'An error occurred. Please try again.',
  //       isDismissible: true,
  //       duration: const Duration(seconds: 5),
  //       backgroundColor: Colors.red[200],
  //       colorText: Colors.black,
  //       snackPosition: getx.SnackPosition.bottom,
  //     );
  //   }
  //   return NsgLoginResponse(isError: true, errorCode: 500);
  // }

  // Future<NsgLoginResponse> verifyVK(NsgSocialLoginResponse response) async {
  //   var login = NsgLoginModel();
  //   login.code = response.code;
  //   login.deviceId = response.deviceId;
  //   login.state = response.state;

  //   try {
  //     var response = await (baseRequest(
  //       function: 'VerifyVK',
  //       headers: getAuthorizationHeader(),
  //       url: '$serverUri/$authorizationApi/PhoneLoginVerifyVK',
  //       method: 'POST',
  //       params: login.toJson(),
  //     ));

  //     var loginResponse = NsgLoginResponse.fromJson(response);
  //     if (loginResponse.errorCode == 0) {
  //       token = loginResponse.token;
  //       isAnonymous = loginResponse.isAnonymous;
  //     }
  //     if (!isAnonymous) {
  //       saveCurrentServerToken();
  //     }
  //     if (!isAnonymous && token != null && token!.isNotEmpty) {
  //       _crossAuth?.publishToken(token!);
  //     }
  //     _notifyTokenChanged();

  //     return loginResponse;
  //   } catch (e) {
  //     getx.Get.snackbar(
  //       'ERROR',
  //       'An error occurred. Please try again.',
  //       isDismissible: true,
  //       duration: const Duration(seconds: 5),
  //       backgroundColor: Colors.red[200],
  //       colorText: Colors.black,
  //       snackPosition: getx.SnackPosition.bottom,
  //     );
  //   }
  //   return NsgLoginResponse(isError: true, errorCode: 500);
  // }

  // Future<NsgLoginResponse> requestGoogle() async {
  //   var login = NsgLoginModel();

  //   try {
  //     var response = await (baseRequest(
  //       function: 'RequestGoogle',
  //       headers: getAuthorizationHeader(),
  //       url: '$serverUri/$authorizationApi/PhoneLoginRequestGoogle',
  //       method: 'POST',
  //       params: login.toJson(),
  //     ));

  //     var loginResponse = NsgLoginResponse.fromJson(response);
  //     if (loginResponse.errorCode == 0) {
  //       token = loginResponse.token;
  //       isAnonymous = loginResponse.isAnonymous;
  //     }
  //     // if (!isAnonymous && saveToken) {
  //     if (!isAnonymous) {
  //       saveCurrentServerToken();
  //     }
  //     if (!isAnonymous && token != null && token!.isNotEmpty) {
  //       _crossAuth?.publishToken(token!);
  //     }
  //     _notifyTokenChanged();

  //     return loginResponse;
  //   } catch (e) {
  //     getx.Get.snackbar(
  //       'ERROR',
  //       'An error occurred. Please try again.',
  //       isDismissible: true,
  //       duration: const Duration(seconds: 5),
  //       backgroundColor: Colors.red[200],
  //       colorText: Colors.black,
  //       snackPosition: getx.SnackPosition.bottom,
  //     );
  //   }
  //   return NsgLoginResponse(isError: true, errorCode: 500);
  // }

  // Future<NsgLoginResponse> verifyGoogle(NsgSocialLoginResponse response) async {
  //   var login = NsgLoginModel();
  //   login.code = response.code;
  //   login.deviceId = response.deviceId;
  //   login.state = response.state;

  //   try {
  //     var response = await (baseRequest(
  //       function: 'VerifyGoogle',
  //       headers: getAuthorizationHeader(),
  //       url: '$serverUri/$authorizationApi/PhoneLoginVerifyGoogle',
  //       method: 'POST',
  //       params: login.toJson(),
  //     ));

  //     var loginResponse = NsgLoginResponse.fromJson(response);
  //     if (loginResponse.errorCode == 0) {
  //       token = loginResponse.token;
  //       isAnonymous = loginResponse.isAnonymous;
  //     }
  //     if (!isAnonymous) {
  //       saveCurrentServerToken();
  //     }
  //     if (!isAnonymous && token != null && token!.isNotEmpty) {
  //       _crossAuth?.publishToken(token!);
  //     }

  //     return loginResponse;
  //   } catch (e) {
  //     getx.Get.snackbar(
  //       'ERROR',
  //       'An error occurred. Please try again.',
  //       isDismissible: true,
  //       duration: const Duration(seconds: 5),
  //       backgroundColor: Colors.red[200],
  //       colorText: Colors.black,
  //       snackPosition: getx.SnackPosition.bottom,
  //     );
  //   }
  //   return NsgLoginResponse(isError: true, errorCode: 500);
  // }

  Future<bool> logout(NsgBaseController controller) async {
    try {
      await baseRequest(function: 'Logout', headers: getAuthorizationHeader(), url: '$serverUri/$authorizationApi/Logout', method: 'GET');
    } catch (ex) {
      debugPrint('ERROR logout: ${ex.toString()}');
    }
    // Сохранённый токен забываем безусловно и дожидаясь удаления. Раньше сброс
    // звался без await внутри `if (!isAnonymous)`, и токен оставался на
    // устройстве: следующий старт поднимал его и слал в CheckToken.
    await resetCurrentServerToken();
    if (!isAnonymous) {
      isAnonymous = true;
      token = '';
    }
    // Tell other tabs to clear auth state
    _crossAuth?.broadcastLogout();
    _notifyTokenChanged();
    await _anonymousLogin(controller.onRetry);
    return true;
  }

  Future resetUserToken() async {
    await resetCurrentServerToken();
    isAnonymous = true;
    token = '';
    _crossAuth?.broadcastLogout();
    _notifyTokenChanged();
  }

  Future<bool> _anonymousLogin(FutureOr<void> Function(Exception)? onRetry) async {
    var response = await (baseRequest(
      function: 'AnonymousLogin',
      url: '$serverUri/$authorizationApi/AnonymousLogin',
      method: 'GET',
      params: {},
      // Без бюджета попытки повтор недостижим: см. authRequestDuration.
      timeout: authRequestTimeout,
      autoRepeate: true,
      // Startup is capped; logout/interactive anonymous login keeps its policy.
      autoRepeateCount: isConnecting ? authConnectMaxAttempts : 10,
      onRetry: onRetry,
    ));

    var loginResponse = NsgLoginResponse.fromJson(response);
    token = loginResponse.token;
    isAnonymous = loginResponse.isAnonymous;
    _notifyTokenChanged();
    return true;
  }

  Future<bool> _checkToken(FutureOr<void> Function(Exception)? onRetry) async {
    var params = <String, dynamic>{};
    params['firebaseToken'] = firebaseToken;
    var response = await (baseRequest(
      function: 'CheckToken',
      headers: getAuthorizationHeader(),
      url: '$serverUri/$authorizationApi/CheckToken',
      method: 'GET',
      params: params,
      // Без бюджета попытки повтор недостижим: см. authRequestDuration.
      timeout: authRequestTimeout,
      autoRepeate: true,
      // Three startup attempts; the host can override the provider budget.
      autoRepeateCount: isConnecting ? authConnectMaxAttempts : 10,
      onRetry: onRetry,
    ));

    var loginResponse = NsgLoginResponse.fromJson(response);
    if (loginResponse.errorCode == 0 || loginResponse.errorCode == 402) {
      //if (!isAnonymous) {
      token = loginResponse.token;
      isAnonymous = loginResponse.isAnonymous;
      if (token.isNotEmpty) {
        _crossAuth?.publishToken(token);
      }
      _notifyTokenChanged();
      //}
      return true;
    }
    throw NsgApiException(NsgApiError(code: loginResponse.errorCode));
  }

  Future<Map<String, String>> _getDeviceParams() async {
    final params = <String, String>{};
    final deviceInfo = DeviceInfoPlugin();

    if (!kIsWeb && Platform.isAndroid) {
      final info = await deviceInfo.androidInfo;
      params['model'] = info.model;
      params['manufacturer'] = info.manufacturer;
      params['versionOS'] = info.version.release;
      params['platform'] = 'Android';
    } else if (!kIsWeb && Platform.isIOS) {
      final info = await deviceInfo.iosInfo;
      params['model'] = info.utsname.machine;
      params['manufacturer'] = 'Apple';
      params['versionOS'] = info.systemVersion;
      params['platform'] = 'iOS';
    } else if (!kIsWeb) {
      params['model'] = '';
      params['manufacturer'] = '';
      params['versionOS'] = '';
      params['platform'] = Platform.operatingSystem;
    } else {
      params['model'] = '';
      params['manufacturer'] = '';
      params['versionOS'] = '';
      params['platform'] = 'WEB';
    }

    return params;
  }

  Future<int> _checkVersion(FutureOr<void> Function(Exception)? onRetry) async {
    var params = await _getDeviceParams();
    params['appId'] = applicationName;
    params['version'] = applicationVersion;

    try {
      // fail-fast: один заход + жёсткий timeout. Раньше autoRepeateCount: 1000 на
      // мёртвой/дёрганой сети превращался в ~бесконечную блокировку старта.
      var response = await (baseRequest(
        function: 'CheckVersion',
        headers: getAuthorizationHeader(),
        url: '$serverUri/$authorizationApi/CheckVersion',
        method: 'GET',
        params: params,
        // fail-fast вместо PR #4 (autoRepeate:true, count:10): version-check вынесен
        // в фон в connect() (unawaited), один заход + timeout(10s) + catch(_) ниже.
        autoRepeate: false,
        autoRepeateCount: 1,
        onRetry: onRetry,
      )).timeout(const Duration(seconds: 10));
      var loginResponse = NsgLoginResponse.fromJson(response);
      return loginResponse.errorCode;
    } on NsgApiException catch (e) {
      if (e.error.code == 404) {
        return 0;
      }
      // прочие серверные ошибки версии — не критично, старт продолжаем
    } catch (_) {
      // сетевой/CORS/timeout сбой — версия не проверена, старт НЕ блокируем
    }
    return 0;
  }

  ///Передает локаль на сервер для получения всех строковых значений в локали пользователя
  Future<int> setLocale({required String languageCode, FutureOr<void> Function(Exception)? onRetry}) async {
    var params = <String, dynamic>{};
    params['locale'] = languageCode;
    try {
      var response = await (baseRequest(
        function: 'SetLocale',
        headers: getAuthorizationHeader(),
        url: '$serverUri/$authorizationApi/SetLocale',
        method: 'GET',
        params: params,
        // Одна попытка и БЕЗ бюджета означало «сплеш навсегда»: 13 % зависаний
        // старта приходилось именно на этот вызов (#1822). Ошибку метод и так
        // проглатывает — старт поедет дальше без установленной локали.
        timeout: authRequestTimeout,
        //добавить реакцию на 404
        autoRepeate: false,
        autoRepeateCount: 1000,
        onRetry: onRetry,
      ));
      var loginResponse = NsgLoginResponse.fromJson(response);
      return loginResponse.errorCode;
    } on NsgApiException catch (e) {
      if (e.error.code == 404) {
        return 0;
      }
    }
    return 0;
  }

  ///Возвращает стандартные заголовки nsg-запроса: авторизация + версия протокола +
  ///хеш схемы + версия приложения.
  ///Имя сохранено для обратной совместимости с 24+ местами вызова.
  Map<String, String> getAuthorizationHeader() {
    var map = <String, String>{};
    if (token != '') map['Authorization'] = token;
    map['X-Nsg-Protocol-Version'] = '$protocolVersion';
    if (schemaHash.isNotEmpty) map['X-Nsg-Schema-Hash'] = schemaHash;
    // Версия приложения — в КАЖДОМ запросе. До этого сервер узнавал её только из
    // CheckVersion: один вызов за старт, который мы не дожидаемся (unawaited в
    // connect) и отправляем ещё до того, как вход заведёт новый токен. Сервер
    // хранил её копией в токене, и она отставала — у каждого узла свой кэш
    // токенов, который не перечитывается, пока токен активен. Человек на свежей
    // сборке получал «обновитесь до версии постарше» примерно на трёх запросах
    // из четырёх (NSG-SOFT/futbolista-tasks#312).
    //
    // Заголовок снимает вопрос в корне: версия приезжает вместе с запросом, о
    // котором и выносится решение. Сервер предпочитает её любой своей копии, а
    // если заголовка нет — работает по-старому.
    if (applicationVersion.isNotEmpty) {
      map['X-Nsg-App-Version'] = applicationVersion;
    }
    return map;
  }

  ///Вызывается при необходимости открыть окно логина
  Future openLoginPage() async {
    if (eventOpenLoginPage != null) {
      await eventOpenLoginPage!();
    } else {}
  }
}

extension _CrossTabAuthExt on NsgDataProvider {
  Future<void> _ensureCrossAuthInitialized() async {
    if (_crossAuth != null) {
      debugPrint('[NsgDataProvider] CrossTabAuth already initialized');
      return;
    }
    debugPrint('[NsgDataProvider] Initializing CrossTabAuth...');
    // Build a stable channel per app only to ensure cross-tab communication works
    // across different server groups (test/main) for the same application
    final channel = 'nsg-auth:$applicationName';
    // Scope должен различать как приложение, так и сервер, чтобы не смешивать токены разных серверов
    final normalizedServer = serverUri.replaceAll(RegExp(r'/+$'), '');
    final scope = '$applicationName|$normalizedServer';
    debugPrint('[NsgDataProvider] Creating CrossTabAuth with channel: $channel, scope: $scope');
    _crossAuth = CrossTabAuth(
      channelName: channel,
      scope: scope,
      onTokenChanged: (tok) async {
        debugPrint('[NsgDataProvider] onTokenChanged callback received token: ${tok != null ? 'length=${tok.length}' : 'null'}');
        if (!applyCrossTabToken(tok)) return;

        if (token.isNotEmpty && saveToken) {
          await saveCurrentServerToken();
        }
        // Смена личности сессии обязана быть наблюдаемой: раньше этот путь был
        // единственным из одиннадцати, который менял token молча.
        _notifyTokenChanged();
      },
      getCurrentToken: () {
        if (!isAnonymous && token.isNotEmpty) return token;
        return null;
      },
    );
    await _crossAuth!.init();
  }

  void _notifyTokenChanged() {
    try {
      _tokenController.add(token);
    } catch (_) {}
    try {
      onTokenChanged?.call(token);
    } catch (_) {}
  }

  /// Переключение сервера требует переинициализации CrossTabAuth (scope меняется)
  Future<void> reinitCrossTabAuthIfNeeded() async {
    if (!kIsWeb) return;
    final normalizedServer = serverUri.replaceAll(RegExp(r'/+$'), '');
    final expectedScope = '$applicationName|$normalizedServer';
    // Если CrossTabAuth еще не создан или scope отличается — переинициализируем
    if (_crossAuth == null || _crossAuth!.scope != expectedScope) {
      try {
        _crossAuth?.dispose();
      } catch (_) {}
      _crossAuth = null;
      await _ensureCrossAuthInitialized();
      // Если после смены сервера токена нет — запросим у соседей в той же scope
      if (token.isEmpty || isAnonymous) {
        _crossAuth?.requestTokenFromPeers();
      }
    }
  }
}
