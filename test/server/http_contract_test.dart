import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:orbiter/orbiter.dart';
import 'package:test/test.dart';

typedef _Reply = ({int status, HttpHeaders headers, List<int> body});

void main() {
  late BackendServer server;
  late HttpClient client;
  late List<Object> reported;

  Future<void> serve(Handler handler, {ErrorHandler? errorHandler}) async {
    server = await BackendServer.bind(
      handler: handler,
      address: InternetAddress.loopbackIPv4,
      port: 0,
      errorHandler: errorHandler,
      onError: (error, _, __) => reported.add(error),
    );
  }

  Future<_Reply> send(String method, String path, [List<int>? body]) async {
    final request = await client.open(method, '127.0.0.1', server.port, path);
    if (body != null) request.add(body);
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    return (
      status: response.statusCode,
      headers: response.headers,
      body: bytes,
    );
  }

  setUp(() {
    client = HttpClient();
    reported = <Object>[];
  });

  tearDown(() async {
    client.close(force: true);
    await server.close(force: true, drainTimeout: const Duration(seconds: 1));
  });

  group('content-type of Map and List bodies', () {
    const json = 'application/json; charset=utf-8';

    test('is application/json when the response declares none', () async {
      await serve((Router()
            ..get('/map', (_) => Response.ok(body: {'a': 'é€'}))
            ..get('/list', (_) => Response.created(body: [1, 'x'])))
          .handler);

      final map = await send('GET', '/map');
      expect(map.headers.value('content-type'), json);
      expect(utf8.decode(map.body), '{"a":"é€"}');

      final list = await send('GET', '/list');
      expect(list.headers.value('content-type'), json);
      expect(utf8.decode(list.body), '[1,"x"]');
    });

    test('keeps a declared content-type, whatever its casing', () async {
      const declared = 'application/problem+json; charset=utf-8';
      await serve((_) => Response.ok(
            body: {'a': 1},
            headers: {
              'Content-Type': [declared],
            },
          ));

      final reply = await send('GET', '/');
      expect(reply.headers['content-type'], [declared]);
    });

    test('does not change byte lists or strings', () async {
      await serve((Router()
            ..get('/bytes', (_) => Response.ok(body: <int>[104, 105]))
            ..get('/text', (_) => Response.ok(body: 'hi')))
          .handler);

      for (final path in ['/bytes', '/text']) {
        final reply = await send('GET', path);
        expect(
            reply.headers.value('content-type'), 'text/plain; charset=utf-8');
        expect(utf8.decode(reply.body), 'hi');
      }
    });
  });

  group('invalid JSON request body', () {
    Future<Response> echo(Request request) async =>
        Response.json({'got': await request.readAsJson()});

    for (final (name, bytes) in [
      ('malformed text', utf8.encode('{bad')),
      ('bytes that are not UTF-8', <int>[0xff, 0xfe]),
    ]) {
      test('$name yields 400 and is not reported', () async {
        await serve(echo);

        final reply = await send('POST', '/', bytes);
        expect(reply.status, 400);
        expect(reply.headers.value('content-type'),
            'application/json; charset=utf-8');
        expect(jsonDecode(utf8.decode(reply.body)),
            {'error': 'Bad Request', 'code': 400});
        expect(reported, isEmpty);
      });
    }

    test('an empty body is still null', () async {
      await serve(echo);

      final reply = await send('POST', '/');
      expect(reply.status, 200);
      expect(jsonDecode(utf8.decode(reply.body)), {'got': null});
    });

    test('reaches a custom errorHandler as a FormatException', () async {
      Object? seen;
      await serve(echo, errorHandler: (error, _, __) {
        seen = error;
        return Response(422);
      });

      final reply = await send('POST', '/', utf8.encode('{bad'));
      expect(reply.status, 422);
      expect(seen, isA<InvalidJsonException>());
      expect(seen, isA<FormatException>());
      expect((seen! as FormatException).source, '{bad');
      expect(reported.single, same(seen));
      expect('$seen', startsWith('InvalidJsonException: '));
      expect('$seen', contains('{bad'));
    });

    test('a FormatException raised by the handler is still a 500', () async {
      await serve((_) => throw const FormatException('server side'));

      final reply = await send('GET', '/');
      expect(reply.status, 500);
      expect(reported, hasLength(1));
    });
  });

  group('HEAD', () {
    test('is served by the GET route, without a body', () async {
      final methods = <String>[];
      await serve((Router()
            ..get('/users/:id', (request) {
              methods.add(request.method);
              return Response.ok(body: {'id': request.pathParam('id')});
            }))
          .handler);

      final reply = await send('HEAD', '/users/7');
      expect(reply.status, 200);
      expect(reply.headers.value('content-type'),
          'application/json; charset=utf-8');
      expect(reply.body, isEmpty);
      expect(methods, ['HEAD']);
    });

    test('an explicit HEAD route wins over GET', () async {
      await serve((Router()
            ..get('/a', (_) => Response.ok())
            ..head('/a', (_) => Response(204)))
          .handler);

      expect((await send('HEAD', '/a')).status, 204);
    });

    test('is listed in allow only when there is a GET route', () async {
      await serve((Router()
            ..get('/g', (_) => Response.ok())
            ..post('/g', (_) => Response.ok())
            ..post('/p', (_) => Response.ok()))
          .handler);

      final get = await send('DELETE', '/g');
      expect(get.status, 405);
      expect(get.headers.value('allow'), 'GET, HEAD, POST');

      final post = await send('HEAD', '/p');
      expect(post.status, 405);
      expect(post.headers.value('allow'), 'POST');
    });

    test('does not consume an endless stream body', () async {
      var produced = 0;
      var sourceClosed = false;
      final cleaned = Completer<void>();
      Stream<List<int>> endless() async* {
        try {
          while (true) {
            produced++;
            yield const [1];
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        } finally {
          sourceClosed = true;
        }
      }

      await serve((Router()
            ..get('/s', (request) {
              request.addCleanupHook(cleaned.complete);
              return Response.ok(body: endless());
            }))
          .handler);

      final reply = await send('HEAD', '/s');
      expect(reply.status, 200);
      await cleaned.future.timeout(const Duration(seconds: 5));
      // A generator may run up to its first `yield` before the cancellation.
      expect(produced, lessThanOrEqualTo(1));
      expect(sourceClosed, produced == 1);
      expect(server.inFlight, 0);
    });

    test('cancels the source and reports a failing cancellation', () async {
      var cancelled = false;
      final cleaned = Completer<void>();
      await serve((request) {
        request.addCleanupHook(cleaned.complete);
        final source = StreamController<List<int>>(onCancel: () {
          cancelled = true;
          throw StateError('cancel failed');
        });
        return Response.ok(body: source.stream);
      });

      expect((await send('HEAD', '/')).status, 200);
      await cleaned.future.timeout(const Duration(seconds: 5));
      expect(cancelled, isTrue);
      expect(reported.single, isA<StateError>());
    });
  });
}
