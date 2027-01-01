import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _FakeFFI implements FFI {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAbApi extends AbApi {
  String token = 'token-a';
  String name = 'alice';
  String netError = '';
  bool isDisabled = false;
  bool loggedIn = true;
  bool failNetwork = false;
  String currentAbName = 'My address book';
  final List<String> requests = [];
  final List<String> resetCalls = [];
  final List<String> savedCaches = [];
  final List<String> cleared = [];
  final Map<String, List<Future<http.Response>>> pending = {};
  Future<String> Function()? onLoadAb;
  void Function(String method, Uri uri, String token)? onRequest;
  Future<void> Function(String token)? onReset;
  int refreshCount = 0;

  @override
  bool get disabled => isDisabled;

  @override
  bool get isLogin => loggedIn;

  @override
  String get networkError => netError;

  @override
  String get userName => name;

  @override
  String get accessToken => token;

  @override
  Future<String> getApiServer() async => 'https://api.test';

  @override
  String getLocalOption(String key) => '';

  @override
  String getLocalFlutterOption(String key) => currentAbName;

  void queue(String path, Future<http.Response> response,
      {String method = 'POST'}) {
    pending.putIfAbsent('$method $path', () => []).add(response);
  }

  http.Response _defaultResponse(Uri uri) {
    switch (uri.path) {
      case '/api/ab/personal':
        return http.Response('{"guid":"personal-guid"}', 200);
      case '/api/ab/settings':
        return http.Response('{"max_peer_one_ab":0}', 200);
      case '/api/ab/shared/profiles':
        return http.Response('{"total":0,"data":[]}', 200);
      case '/api/ab/peers':
        return http.Response('{"total":0,"data":[]}', 200);
      case '/api/ab':
        return http.Response(
            jsonEncode({
              'data': jsonEncode({
                'tags': [],
                'peers': [],
                'tag_colors': '{}'
              })
            }),
            200);
      default:
        if (uri.path.startsWith('/api/ab/tags/')) {
          return http.Response('[]', 200);
        }
        return http.Response('{}', 200);
    }
  }

  Future<http.Response> _send(
      String method, Uri uri, String requestToken) {
    requests.add('$method ${uri.path}?${uri.query}@$requestToken');
    onRequest?.call(method, uri, requestToken);
    if (failNetwork) {
      return Future<http.Response>.error(StateError('network down'));
    }
    final queue = pending['$method ${uri.path}'];
    if (queue != null && queue.isNotEmpty) {
      return queue.removeAt(0);
    }
    return Future.value(_defaultResponse(uri));
  }

  @override
  Future<http.Response> get(Uri uri, String requestToken,
      {Map<String, String>? headers}) {
    return _send('GET', uri, requestToken);
  }

  @override
  Future<http.Response> post(Uri uri, String requestToken,
      {Map<String, String>? headers, String? body}) {
    return _send('POST', uri, requestToken);
  }

  @override
  Future<http.Response> put(Uri uri, String requestToken,
      {Map<String, String>? headers, String? body}) {
    return _send('PUT', uri, requestToken);
  }

  @override
  Future<http.Response> delete(Uri uri, String requestToken,
      {Map<String, String>? headers, String? body}) {
    return _send('DELETE', uri, requestToken);
  }

  @override
  Future<void> resetSessionIfCurrent(String requestToken) async {
    resetCalls.add(requestToken);
    if (onReset != null) {
      await onReset!(requestToken);
    }
  }

  @override
  Future<String> loadAb() => onLoadAb != null ? onLoadAb!() : Future.value('null');

  @override
  void saveAb(String json) {
    savedCaches.add(json);
  }

  @override
  Future<void> clearAb() async {
    cleared.add(token);
  }

  @override
  void refreshTab() {
    refreshCount += 1;
  }

  @override
  String translateText(String key) => key;
}

http.Response _json(Object data, [int status = 200]) =>
    http.Response(jsonEncode(data), status);

void main() {
  late _FakeAbApi api;
  late AbModel model;

  setUp(() {
    api = _FakeAbApi();
    model = AbModel(WeakReference<FFI>(_FakeFFI()), api: api);
    api.onReset = (requestToken) async {
      if (api.token == requestToken) {
        api.token = '';
        await model.reset();
      }
    };
  });

  test('delayed cached A after login B is rejected', () async {
    api.token = 'token-a';
    final cacheLoad = Completer<String>();
    api.onLoadAb = () => cacheLoad.future;
    final loading = model.loadCache();
    await Future<void>.delayed(Duration.zero);

    api.token = 'token-b';
    cacheLoad.complete(jsonEncode({
      'access_token': 'token-a',
      'ab_entries': [
        {
          'guid': 'g-a',
          'name': 'My address book',
          'tags': ['tag-a'],
          'peers': [
            {'id': 'A-peer', 'alias': 'A'}
          ],
          'tag_colors': '{}'
        }
      ]
    }));
    await loading;

    expect(api.token, 'token-b');
    expect(model.addressbooks, isEmpty);
    expect(model.currentName.value, isEmpty);
  });

  test('A pagination then B keeps pages bound to A and lets B pull', () async {
    api.token = 'token-a';
    api.queue('/api/ab/peers', Future.value(_json({
      'total': 200,
      'data': [
        {'id': 'A-peer-1'}
      ]
    })));
    api.queue('/api/ab/peers', Future.value(_json({
      'total': 200,
      'data': [
        {'id': 'A-peer-2'}
      ]
    })));
    var peerRequests = 0;
    api.onRequest = (method, uri, requestToken) {
      if (uri.path == '/api/ab/peers') {
        peerRequests += 1;
        if (peerRequests == 2) {
          api.token = 'token-b';
        }
      }
    };

    await model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    expect(api.token, 'token-b');
    expect(api.requests.where((r) => r.contains('/api/ab/peers')),
        everyElement(contains('@token-a')));
    expect(api.requests.where((r) => r.contains('@token-b')), isEmpty);
    expect(model.current.peers, isEmpty);

    api.onRequest = null;
    api.queue('/api/ab/peers', Future.value(_json({
      'total': 1,
      'data': [
        {'id': 'B-peer'}
      ]
    })));
    await model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    expect(model.current.peers.map((e) => e.id), ['B-peer']);
    expect(api.token, 'token-b');
  });

  test('late old 401 after logout/login does not clear new token', () async {
    api.token = 'token-a';
    final oldResponse = Completer<http.Response>();
    api.queue('/api/ab/peers', oldResponse.future);
    final started = Completer<void>();
    api.onRequest = (method, uri, requestToken) {
      if (uri.path == '/api/ab/peers' && !started.isCompleted) {
        started.complete();
      }
    };
    final oldPull = model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    await started.future;

    api.token = '';
    await model.reset();
    api.token = 'token-b';
    oldResponse.complete(
        http.Response('{"error":"invalid or expired session"}', 401));
    await oldPull;

    expect(api.token, 'token-b');
    expect(api.resetCalls, isEmpty);
    expect(model.addressbooks, isEmpty);
  });

  test('late old success after logout/login does not overwrite B', () async {
    api.token = 'token-a';
    final oldResponse = Completer<http.Response>();
    api.queue('/api/ab/peers', oldResponse.future);
    final started = Completer<void>();
    api.onRequest = (method, uri, requestToken) {
      if (uri.path == '/api/ab/peers' && !started.isCompleted) {
        started.complete();
      }
    };
    final oldPull = model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    await started.future;

    api.token = '';
    await model.reset();
    api.token = 'token-b';
    api.onRequest = null;
    api.queue('/api/ab/peers', Future.value(_json({
      'total': 1,
      'data': [
        {'id': 'B-peer'}
      ]
    })));
    await model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    expect(model.current.peers.map((e) => e.id), ['B-peer']);
    final savedAfterB = api.savedCaches.length;

    oldResponse.complete(_json({
      'total': 1,
      'data': [
        {'id': 'A-peer'}
      ]
    }));
    await oldPull;

    expect(model.current.peers.map((e) => e.id), ['B-peer']);
    expect(api.savedCaches.length, savedAfterB);
    final cache = jsonDecode(api.savedCaches.last) as Map<String, dynamic>;
    expect(cache['access_token'], 'token-b');
    expect(api.resetCalls, isEmpty);
  });

  test('current structured 401 resets token; plain proxy 401 keeps it',
      () async {
    api.token = 'token-a';
    api.queue('/api/ab/personal',
        Future.value(http.Response('{"error":"invalid or expired session"}', 401)));
    await model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    expect(api.resetCalls, ['token-a']);
    expect(api.token, isEmpty);
    expect(model.addressbooks, isEmpty);

    api.token = 'token-a';
    api.resetCalls.clear();
    api.queue('/api/ab/personal',
        Future.value(http.Response('Unauthorized', 401)));
    await model.pullAb(force: ForcePullAb.listAndCurrent, quiet: true);
    expect(api.token, 'token-a');
    expect(api.resetCalls, isEmpty);
  });
}
