import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _FakeFFI implements FFI {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUserApi extends UserApi {
  _FakeUserApi({Map<String, String>? initial})
      : storage = initial ??
            {
              'access_token': 'token-a',
              'user_info':
                  '{"name":"alice","display_name":"Alice","status":1}',
            };

  final Map<String, String> storage;
  final List<String> writes = [];
  final List<Map<String, String>> snapshots = [];
  final List<String> reboundTokens = [];
  String? gatedToken;
  Completer<void>? tokenWriteGate;
  Completer<void>? tokenWriteStarted;
  int failNonEmptyTokenWrites = 0;
  int failUserInfoWrites = 0;

  @override
  bool isDisableAccount() => false;

  @override
  String getLocalOption(String key) => storage[key] ?? '';

  @override
  Future<void> setLocalOption(String key, String value) async {
    writes.add('$key=${key == 'user_info' ? '<json>' : value}');
    if (key == 'access_token' &&
        value.isNotEmpty &&
        value == gatedToken &&
        tokenWriteGate != null) {
      if (tokenWriteStarted != null && !tokenWriteStarted!.isCompleted) {
        tokenWriteStarted!.complete();
      }
      await tokenWriteGate!.future;
    }
    if (key == 'access_token' &&
        value.isNotEmpty &&
        failNonEmptyTokenWrites > 0) {
      failNonEmptyTokenWrites -= 1;
      throw StateError('token storage failure');
    }
    if (key == 'user_info' && failUserInfoWrites > 0) {
      failUserInfoWrites -= 1;
      throw StateError('user_info storage failure');
    }
    storage[key] = value;
    snapshots.add(Map.of(storage));
  }

  @override
  Future<String> getApiServer() async => 'https://api.test';

  @override
  Future<String> getMyId() async => 'id-1';

  @override
  Future<String> getUuid() async => 'uuid-1';

  @override
  Future<http.Response> post(Uri uri,
          {Map<String, String>? headers, Object? body}) async =>
      http.Response('{}', 200);

  @override
  void rebindOtherModels(String token) {
    reboundTokens.add(token);
  }

  @override
  Future<void> resetOtherModels() async {}

  @override
  Future<void> updateOtherModels() async {}

  @override
  String translateText(String key) => key;

  @override
  String showLoading(String text) => 'tag';

  @override
  void dismissByTag(String tag) {}
}

Map<String, dynamic> _authBody(String token, String name) => {
      'type': 'access_token',
      'access_token': token,
      'user': {'name': name, 'display_name': name, 'status': 1},
    };

String _nameFromStorage(Map<String, String> storage) {
  final raw = storage['user_info'] ?? '';
  if (raw.isEmpty) return '';
  final decoded = jsonDecode(raw);
  return decoded is Map ? (decoded['name'] ?? '').toString() : '';
}

String _storedName(_FakeUserApi api) => _nameFromStorage(api.storage);

void _expectConsistentSnapshots(_FakeUserApi api) {
  const expectedNames = {
    'token-a': 'alice',
    'token-b': 'bob',
    'token-c': 'carol',
  };
  for (final snapshot in api.snapshots) {
    final token = snapshot['access_token'] ?? '';
    if (expectedNames.containsKey(token)) {
      expect(_nameFromStorage(snapshot), expectedNames[token]);
    }
  }
}

void main() {
  late _FakeUserApi api;
  late UserModel model;

  setUp(() {
    api = _FakeUserApi();
    model = UserModel(WeakReference<FFI>(_FakeFFI()), api: api);
    model.userName.value = 'alice';
  });

  test('delayed OIDC storage commits before close and keeps state consistent',
      () async {
    api.gatedToken = 'token-b';
    api.tokenWriteGate = Completer<void>();
    api.tokenWriteStarted = Completer<void>();
    var active = true;
    var closed = false;
    final flow = awaitOidcLoginCallback(
      authBody: _authBody('token-b', 'bob'),
      isActive: () => active,
      cbLogin: (body, isCurrent) async {
        final ok = await completeOidcLogin(
          authBody: body,
          userModel: model,
          isActive: isCurrent,
        );
        if (!ok || !isCurrent()) return false;
        closed = true;
        return true;
      },
    );
    await api.tokenWriteStarted!.future;

    expect(closed, isFalse);
    expect(api.storage['access_token'], isEmpty);
    expect(_storedName(api), 'bob');
    expect(model.userName.value, 'alice');
    expect(api.reboundTokens, isEmpty);

    api.tokenWriteGate!.complete();
    expect(await flow, isTrue);
    expect(closed, isTrue);
    expect(api.storage['access_token'], 'token-b');
    expect(_storedName(api), 'bob');
    expect(model.userName.value, 'bob');
    expect(api.reboundTokens, ['token-b']);
    _expectConsistentSnapshots(api);
  });

  test('OIDC dialog closes only after delayed authoritative commit', () async {
    api.gatedToken = 'token-b';
    api.tokenWriteGate = Completer<void>();
    api.tokenWriteStarted = Completer<void>();
    var closed = false;
    final flow = awaitOidcLoginCallback(
      authBody: _authBody('token-b', 'bob'),
      isActive: () => true,
      cbLogin: (body, isCurrent) => commitOidcLoginAndClose(
        authBody: body,
        userModel: model,
        isActive: isCurrent,
        closeDialog: () {
          closed = true;
        },
      ),
    );
    await api.tokenWriteStarted!.future;
    expect(closed, isFalse);
    expect(api.storage['access_token'], isEmpty);
    expect(model.userName.value, 'alice');

    api.tokenWriteGate!.complete();
    expect(await flow, isTrue);
    expect(closed, isTrue);
    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    _expectConsistentSnapshots(api);
  });

  test('dialog close and model update happen after delayed OIDC commit',
      () async {
    api.gatedToken = 'token-b';
    api.tokenWriteGate = Completer<void>();
    api.tokenWriteStarted = Completer<void>();
    final events = <String>[];
    final dialogResult = Completer<bool?>();
    void closeDialog(bool result) {
      events.add('close-dialog');
      expect(api.storage['access_token'], 'token-b');
      expect(_storedName(api), 'bob');
      expect(model.userName.value, 'bob');
      if (!dialogResult.isCompleted) {
        dialogResult.complete(result);
      }
    }

    final flow = runLoginDialog(
      showDialog: () {
        events.add('show-dialog');
        unawaited(awaitOidcLoginCallback(
          authBody: _authBody('token-b', 'bob'),
          isActive: () => true,
          cbLogin: (body, isCurrent) => commitOidcLoginAndClose(
            authBody: body,
            userModel: model,
            isActive: isCurrent,
            closeDialog: () => closeDialog(true),
          ),
        ));
        return dialogResult.future;
      },
      closeAuth: () async {
        events.add('close-auth');
      },
      updateModels: () async {
        events.add('update-models');
        expect(api.storage['access_token'], 'token-b');
        expect(model.userName.value, 'bob');
      },
    );
    await api.tokenWriteStarted!.future;
    expect(events, ['show-dialog']);
    expect(api.storage['access_token'], isEmpty);

    api.tokenWriteGate!.complete();
    expect(await flow, isTrue);
    expect(events,
        ['show-dialog', 'close-dialog', 'close-auth', 'update-models']);
    _expectConsistentSnapshots(api);
  });

  test('incomplete or malformed OIDC response is rejected without mutation',
      () async {
    final invalidBodies = <Map<String, dynamic>>[
      {},
      {'type': 'access_token', 'user': {'name': 'bob'}},
      {'type': 'access_token', 'access_token': '', 'user': {'name': 'bob'}},
      {'type': 'access_token', 'access_token': 'token-b'},
      {
        'type': 'access_token',
        'access_token': 'token-b',
        'user': {'name': '   '}
      },
      {'type': 'email_check', 'access_token': 'token-b', 'user': {'name': 'bob'}},
      {'type': 'access_token', 'access_token': 'token-b', 'user': 'bad'},
    ];
    for (final body in invalidBodies) {
      final ok = await completeOidcLogin(
        authBody: body,
        userModel: model,
        isActive: () => true,
      );
      expect(ok, isFalse);
      expect(api.storage['access_token'], 'token-a');
      expect(_storedName(api), 'alice');
      expect(model.userName.value, 'alice');
      expect(api.writes, isEmpty);
      expect(api.reboundTokens, isEmpty);
    }
    await expectLater(
      model.storeLoginSession(token: 'token-b', userInfo: null),
      throwsFormatException,
    );
    await expectLater(
      model.storeLoginSession(token: 'token-b', userInfo: 'bad json'),
      throwsFormatException,
    );
    await expectLater(
      model.storeLoginSession(token: '   ', userInfo: jsonEncode({'name': 'bob'})),
      throwsFormatException,
    );
    expect(api.storage['access_token'], 'token-a');
    expect(_storedName(api), 'alice');
    expect(api.writes, isEmpty);
  });

  test('shared password/2FA session store validates token and user', () async {
    expect(
      await storeLoginResponseSession(
        resp: LoginResponse(type: 'access_token', access_token: 'token-b'),
        userModel: model,
      ),
      isFalse,
    );
    expect(
      await storeLoginResponseSession(
        resp: LoginResponse(
          type: 'access_token',
          access_token: 'token-b',
          user: UserPayload.fromJson({'name': '   '}),
        ),
        userModel: model,
      ),
      isFalse,
    );
    expect(
      await storeLoginResponseSession(
        resp: LoginResponse(type: 'access_token', user: UserPayload.fromJson({'name': 'bob'})),
        userModel: model,
      ),
      isFalse,
    );
    expect(api.storage['access_token'], 'token-a');
    expect(_storedName(api), 'alice');
    expect(api.writes, isEmpty);

    expect(
      await storeLoginResponseSession(
        resp: LoginResponse.fromJson(_authBody('token-b', 'bob')),
        userModel: model,
      ),
      isTrue,
    );
    expect(api.storage['access_token'], 'token-b');
    expect(_storedName(api), 'bob');
    expect(model.userName.value, 'bob');
  });

  test('storage failure rolls back to consistent previous session', () async {
    api.failNonEmptyTokenWrites = 1;
    final ok = await completeOidcLogin(
      authBody: _authBody('token-b', 'bob'),
      userModel: model,
      isActive: () => true,
    );
    expect(ok, isFalse);
    expect(api.storage['access_token'], 'token-a');
    expect(_storedName(api), 'alice');
    expect(model.userName.value, 'alice');
    expect(api.reboundTokens, isEmpty);

    final restarted = _FakeUserApi(initial: Map.of(api.storage));
    expect(restarted.getLocalOption('access_token'), 'token-a');
    expect(_storedName(restarted), 'alice');
    _expectConsistentSnapshots(api);
  });

  test('profile write failure rolls back without mismatched session',
      () async {
    api.failUserInfoWrites = 1;
    final ok = await completeOidcLogin(
      authBody: _authBody('token-b', 'bob'),
      userModel: model,
      isActive: () => true,
    );
    expect(ok, isFalse);
    expect(api.storage['access_token'], 'token-a');
    expect(_storedName(api), 'alice');
    expect(model.userName.value, 'alice');
    expect(api.reboundTokens, isEmpty);
    _expectConsistentSnapshots(api);

    final restarted = _FakeUserApi(initial: Map.of(api.storage));
    expect(restarted.getLocalOption('access_token'), 'token-a');
    expect(_storedName(restarted), 'alice');
  });

  test('failed rollback clears partially written login to logged-out state',
      () async {
    api.failNonEmptyTokenWrites = 2;
    final ok = await completeOidcLogin(
      authBody: _authBody('token-b', 'bob'),
      userModel: model,
      isActive: () => true,
    );
    expect(ok, isFalse);
    expect(api.storage['access_token'] ?? '', isEmpty);
    expect(api.storage['user_info'] ?? '', isEmpty);
    expect(model.userName.value, isEmpty);
    _expectConsistentSnapshots(api);
  });

  test('cancel during delayed storage rolls back and does not close',
      () async {
    api.gatedToken = 'token-b';
    api.tokenWriteGate = Completer<void>();
    api.tokenWriteStarted = Completer<void>();
    var active = true;
    var closed = false;
    final commit = awaitOidcLoginCallback(
      authBody: _authBody('token-b', 'bob'),
      isActive: () => active,
      cbLogin: (body, isCurrent) => commitOidcLoginAndClose(
        authBody: body,
        userModel: model,
        isActive: isCurrent,
        closeDialog: () {
          closed = true;
        },
      ),
    );
    await api.tokenWriteStarted!.future;
    active = false;
    api.tokenWriteGate!.complete();
    expect(await commit, isFalse);
    expect(closed, isFalse);
    expect(api.storage['access_token'], 'token-a');
    expect(_storedName(api), 'alice');
    expect(model.userName.value, 'alice');
    expect(api.reboundTokens, isEmpty);
    _expectConsistentSnapshots(api);
  });

  test('new attempt supersedes cancelled delayed attempt', () async {
    api.gatedToken = 'token-b';
    api.tokenWriteGate = Completer<void>();
    api.tokenWriteStarted = Completer<void>();
    var oldActive = true;
    final oldCommit = completeOidcLogin(
      authBody: _authBody('token-b', 'bob'),
      userModel: model,
      isActive: () => oldActive,
    );
    await api.tokenWriteStarted!.future;

    oldActive = false;
    final newCommit = completeOidcLogin(
      authBody: _authBody('token-c', 'carol'),
      userModel: model,
      isActive: () => true,
    );
    api.tokenWriteGate!.complete();
    expect(await oldCommit, isFalse);
    expect(await newCommit, isTrue);
    expect(api.storage['access_token'], 'token-c');
    expect(_storedName(api), 'carol');
    expect(model.userName.value, 'carol');
    expect(api.reboundTokens, ['token-c']);
    _expectConsistentSnapshots(api);
  });

  test('callback helper rejects result that became stale during await',
      () async {
    final response = Completer<bool>();
    final started = Completer<void>();
    var active = true;
    final flow = awaitOidcLoginCallback(
      authBody: _authBody('token-b', 'bob'),
      isActive: () => active,
      cbLogin: (body, isCurrent) async {
        started.complete();
        final result = await response.future;
        if (!result || !isCurrent()) return false;
        return true;
      },
    );
    await started.future;
    var completed = false;
    flow.then((_) {
      completed = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    active = false;
    response.complete(true);
    expect(await flow, isFalse);
  });
}
