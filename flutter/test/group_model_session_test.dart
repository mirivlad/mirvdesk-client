import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/models/group_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _FakeFFI implements FFI {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGroupApi extends GroupApi {
  String token = 'token-a';
  String name = 'alice';
  String netError = '';
  bool isDisabled = false;
  bool loggedIn = true;
  bool failNetwork = false;
  final List<String> requests = [];
  final List<String> resetCalls = [];
  final List<String> savedCaches = [];
  final Map<String, List<Future<http.Response>>> pending = {};
  void Function(String path, String token)? onRequest;
  Future<void> Function(String token)? onReset;
  int notifyCount = 0;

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

  http.Response _success(Uri uri) {
    switch (uri.path) {
      case '/api/device-group/accessible':
        return http.Response(jsonEncode({'total': 0, 'data': []}), 200);
      case '/api/users':
        return http.Response(
            jsonEncode({
              'total': 1,
              'data': [
                {'name': name}
              ]
            }),
            200);
      case '/api/peers':
        return http.Response(jsonEncode({'total': 0, 'data': []}), 200);
      default:
        return http.Response('{}', 200);
    }
  }

  @override
  Future<http.Response> get(Uri uri, String requestToken) {
    requests.add('${uri.path}@$requestToken');
    onRequest?.call(uri.path, requestToken);
    if (failNetwork) {
      return Future<http.Response>.error(StateError('network down'));
    }
    final queue = pending[uri.path];
    if (queue != null && queue.isNotEmpty) {
      return queue.removeAt(0);
    }
    return Future.value(_success(uri));
  }

  @override
  Future<void> resetSessionIfCurrent(String requestToken) async {
    resetCalls.add(requestToken);
    if (onReset != null) {
      await onReset!(requestToken);
    }
  }

  @override
  void notifyLoad() {
    notifyCount += 1;
  }

  @override
  void saveCache(String json) {
    savedCaches.add(json);
  }

  @override
  Future<String> loadCache() async => '{}';

  @override
  Future<void> clearCache() async {}

  @override
  String translateText(String key) => key;
}

http.Response _jsonResponse(Object data, [int status = 200]) =>
    http.Response(jsonEncode(data), status);

void main() {
  late _FakeGroupApi api;
  late GroupModel model;

  setUp(() {
    api = _FakeGroupApi();
    model = GroupModel(WeakReference<FFI>(_FakeFFI()), api: api);
    api.onReset = (requestToken) async {
      if (api.token == requestToken) {
        api.token = '';
        await model.reset();
      }
    };
  });

  test('old 401 then new login then network failure keeps new token',
      () async {
    api.pending['/api/device-group/accessible'] = [
      Future.value(
          http.Response('{"error":"invalid or expired session"}', 401))
    ];
    await model.pull();
    expect(api.resetCalls, ['token-a']);
    expect(api.token, isEmpty);

    api.token = 'token-b';
    api.name = 'bob';
    api.loggedIn = true;
    api.failNetwork = true;
    await model.pull();

    expect(api.token, 'token-b');
    expect(api.resetCalls, ['token-a']);
    expect(model.groupLoading.value, isFalse);
  });

  test('late successful old response after logout/login is ignored', () async {
    final oldResponse = Completer<http.Response>();
    api.pending['/api/device-group/accessible'] = [oldResponse.future];
    final started = Completer<void>();
    api.onRequest = (path, requestToken) {
      if (!started.isCompleted) started.complete();
    };
    final oldPull = model.pull();
    await started.future;

    api.token = '';
    await model.reset();

    api.token = 'token-b';
    api.name = 'bob';
    api.loggedIn = true;
    api.onRequest = null;
    api.pending['/api/device-group/accessible'] = [
      Future.value(_jsonResponse({
        'total': 1,
        'data': [
          {'name': 'B-group'}
        ]
      }))
    ];
    await model.pull();
    expect(model.deviceGroups.map((e) => e.name), ['B-group']);
    final savedAfterB = api.savedCaches.length;

    oldResponse.complete(_jsonResponse({
      'total': 1,
      'data': [
        {'name': 'A-group'}
      ]
    }));
    await oldPull;

    expect(model.deviceGroups.map((e) => e.name), ['B-group']);
    expect(api.savedCaches.length, savedAfterB);
    expect(api.resetCalls, isEmpty);
    expect(api.token, 'token-b');
  });

  test('late old 401 after logout/login does not clear new token', () async {
    final oldResponse = Completer<http.Response>();
    api.pending['/api/device-group/accessible'] = [oldResponse.future];
    final started = Completer<void>();
    api.onRequest = (path, requestToken) {
      if (!started.isCompleted) started.complete();
    };
    final oldPull = model.pull();
    await started.future;

    api.token = '';
    await model.reset();
    api.token = 'token-b';
    api.name = 'bob';
    api.loggedIn = true;
    api.onRequest = null;
    await model.pull();
    expect(api.token, 'token-b');

    oldResponse.complete(
        http.Response('{"error":"invalid or expired session"}', 401));
    await oldPull;

    expect(api.token, 'token-b');
    expect(api.resetCalls, isEmpty);
    expect(model.deviceGroups, isEmpty);
  });

  test('proxy 401 responses keep the current token', () async {
    api.pending['/api/users'] = [
      Future.value(http.Response('Unauthorized', 401))
    ];
    await model.pull();
    expect(api.token, 'token-a');
    expect(api.resetCalls, isEmpty);

    api.pending['/api/users'] = [
      Future.value(http.Response('{"error":"Unauthorized"}', 401))
    ];
    await model.pull();
    expect(api.token, 'token-a');
    expect(api.resetCalls, isEmpty);
  });

  test('structured server expiry or revocation clears the current session',
      () async {
    api.pending['/api/users'] = [
      Future.value(
          http.Response('{"error":"invalid or expired session"}', 401))
    ];
    await model.pull();
    expect(api.resetCalls, ['token-a']);
    expect(api.token, isEmpty);
    expect(model.deviceGroups, isEmpty);
    expect(model.users, isEmpty);
  });

  test('old A loading does not block B pull and late A is ignored', () async {
    final oldResponse = Completer<http.Response>();
    api.pending['/api/device-group/accessible'] = [oldResponse.future];
    final oldStarted = Completer<void>();
    api.onRequest = (path, requestToken) {
      if (!oldStarted.isCompleted) oldStarted.complete();
    };
    final oldPull = model.pull();
    await oldStarted.future;
    expect(model.groupLoading.value, isTrue);

    // Commit B without an explicit GroupModel reset.
    api.token = 'token-b';
    api.name = 'bob';
    api.onRequest = null;
    final bResponse = Completer<http.Response>();
    api.pending['/api/device-group/accessible'] = [bResponse.future];
    final bPull = model.pull();
    await Future<void>.delayed(Duration.zero);
    expect(api.requests.where((r) => r.endsWith('@token-b')), isNotEmpty);
    expect(model.groupLoading.value, isTrue);

    oldResponse.complete(_jsonResponse({
      'total': 1,
      'data': [
        {'name': 'A-group'}
      ]
    }));
    await oldPull;
    expect(model.groupLoading.value, isTrue);
    expect(model.deviceGroups, isEmpty);

    bResponse.complete(_jsonResponse({
      'total': 1,
      'data': [
        {'name': 'B-group'}
      ]
    }));
    await bPull;
    expect(model.deviceGroups.map((e) => e.name), ['B-group']);
    expect(model.users.map((e) => e.name), ['bob']);
    expect(model.groupLoading.value, isFalse);

    api.pending['/api/device-group/accessible'] = [
      Future.value(_jsonResponse({
        'total': 1,
        'data': [
          {'name': 'B2-group'}
        ]
      }))
    ];
    final requestCount = api.requests.length;
    await model.pull(force: true);
    expect(api.requests.length, greaterThan(requestCount));
    expect(model.deviceGroups.map((e) => e.name), ['B2-group']);
    expect(model.groupLoading.value, isFalse);
  });

  test('successful pull applies data and saves cache for its token', () async {
    api.pending['/api/device-group/accessible'] = [
      Future.value(_jsonResponse({
        'total': 1,
        'data': [
          {'name': 'Operations'}
        ]
      }))
    ];
    api.pending['/api/users'] = [
      Future.value(_jsonResponse({
        'total': 2,
        'data': [
          {'name': 'bob'},
          {'name': 'alice'}
        ]
      }))
    ];
    api.pending['/api/peers'] = [
      Future.value(_jsonResponse({
        'total': 1,
        'data': [
          {
            'id': '123',
            'info': {'username': 'u', 'os': 'Linux', 'device_name': 'host'},
            'status': 1,
            'user': 'u',
            'user_name': 'u'
          }
        ]
      }))
    ];

    await model.pull();

    expect(model.deviceGroups.map((e) => e.name), ['Operations']);
    expect(model.users.map((e) => e.name), ['alice', 'bob']);
    expect(model.peers.map((e) => e.id), ['123']);
    expect(model.initialized, isTrue);
    expect(model.groupLoading.value, isFalse);
    expect(api.notifyCount, 1);
    expect(api.savedCaches, isNotEmpty);
    final cache = jsonDecode(api.savedCaches.last) as Map<String, dynamic>;
    expect(cache['access_token'], 'token-a');
    expect(cache['device_groups'], [
      {'name': 'Operations'}
    ]);
  });
}
