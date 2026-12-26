import 'package:flutter_test/flutter_test.dart';
import 'package:nsg_data/nsg_data_provider.dart';

/// Так заголовок отрезает приложение (`serverRefusalText`): первая строка с
/// « -> », за ней пустая.
String _withoutHeader(String message) {
  final text = message.replaceAll('\r\n', '\n').trim();
  final gap = text.indexOf('\n\n');
  if (gap <= 0) return text;
  final head = text.substring(0, gap);
  if (!head.contains(' -> ') || head.contains('\n')) return text;
  return text.substring(gap).trim();
}

void main() {
  const refusal = 'Срок окончания обратной связи не может быть раньше публикации черновика.';
  const host = 'https://test.futbolista.me:5077/Api/StadiumRentTime/Post';
  final longUrl = '$host?ReadReferences=${List.filled(60, 'tournamentsTable.tournamentId').join(',')}';

  String message(String data, {bool splitTrace = false}) =>
      nsgClientServerMessage(data, fallback: 'fallback', splitTrace: splitTrace);

  for (final gap in ['\r\n\r\n', '\n\n']) {
    test('длинный адрес не съедает текст (${gap.length} знака перевода строки)', () {
      final result = message('$longUrl -> BadRequest$gap$refusal');
      expect(_withoutHeader(result), refusal);
      expect(result, startsWith(host));
      expect(result, contains(' -> BadRequest$gap'));
      expect(result.length, lessThan(300 + 30 + refusal.length));
    });
  }

  test('адрес с пробелами и кириллицей — тоже заголовок', () {
    final url = '$host?Filter=${List.filled(40, 'Лига дублёров').join(' ')}';
    expect(_withoutHeader(message('$url -> BadRequest\r\n\r\n$refusal')), refusal);
  });

  test('короткий адрес: сообщение прежнее', () {
    const data = '$host -> Conflict\r\n\r\n$refusal';
    expect(message(data), data);
    expect(_withoutHeader(message(data)), refusal);
  });

  test('текст сервера режется до 300 и с заголовком, и без него', () {
    final long = 'я' * 500;
    expect(_withoutHeader(message('$longUrl -> BadRequest\r\n\r\n$long')), 'я' * 300);
    expect(message(long), 'я' * 300);
  });

  test('текст без заголовка не меняется', () {
    expect(message(refusal), refusal);
    expect(message('Строка 1\n\nСтрока 2'), 'Строка 1\n\nСтрока 2');
    // Стрелка в самом тексте заголовком не считается.
    final own = 'Матч А -> Б\n\n${'я' * 400}';
    expect(message(own), own.substring(0, 300));
  });

  test('текст из JSON и след исключения 500', () {
    expect(
      _withoutHeader(nsgClientServerMessage({'message': '$longUrl -> BadRequest\r\n\r\n$refusal'}, fallback: 'fallback')),
      refusal,
    );
    expect(message('$longUrl -> Error\r\n\r\nOuter ---> $refusal', splitTrace: true), refusal);
  });
}
