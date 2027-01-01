import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _FakeFFI implements FFI {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUserApi extends UserApi {
  bool disabled = false;
  final Map<String, String> storage = {
    'access_token': 'token-a',
    'user_info': '{"name":"alice","display_name":"Alice","status":1}',
  };
  Completer<void>? clearTokenGate;
  Completer<void>? userInfoGate;
  Completer<void>? userInfoWriteStarted;
  Completer<void>? getApiServerGate;
  Future<http.Response> Function(
      Uri uri, Map<String, String>? headers, Object? body)? onPost;
  int resetOtherCalls = 0;
  int updateOtherCalls = 0;
  final List<String> dismissed = [];
  final List<String> reboundTokens = [];
  final List<String> posts = [];
  final List<Map<String, String>?> postHeaders = [];
  String? shownLoading;

  @override
  bool isDisableAccount() => disabled;

  @override
  String getLocalOption(String key) => storage[key] ?? '';

  @override
  Future<void> setLocalOption(String key, String value) async {
    if (key == 'access_token' && value.isEmpty && clearTokenGate != null) {
      await clearTokenGate!.future;
    }
    if (key == 'user_info' &&
        value.isNotEmpty &&
        userInfoGate != null) {
      if (userInfoWriteStarted != null && !userInfoWriteStarted!.isCompleted) {
        userInfoWriteStarted!.complete();
      }
      await userInfoGate!.future;
    }
    storage[key] = value;
  }

  @override
  Future<String> getApiServer() async {
    if (getApiServerGate != null) {
      await getApiServerGate!.future;
    }
    return 'https://api.test';
  }

  @override
  Future<String> getMyId() async => 'id-1';

  @override
  Future<String> getUuid() async => 'uuid-1';

  @override
  Future<http.Response> post(Uri uri,
      {Map<String, String>? headers, Object? body}) {
    posts.add(uri.path);
    postHeaders.add(headers);
    if (onPost != null) {
      return onPost!(uri, headers, body);
    }
    return Future.value(http.Response('{}', 200));
  }

  @override
  void rebindOtherModels(String token) {
    reboundTokens.add(token);
  }

  @override
  Future<void> resetOtherModels() async {
    resetOtherCalls += 1;
  }

  @override
  Future<void> updateOtherModels() async {
    updateOtherCalls += 1;
  }

  @override
  String translateText(String key) => key;

  @override
  String showLoading(String text) {
    shownLoading = text;
    return 'loading-tag';
  }

  @override
  void dismissByTag(String tag) {
    dismissed.add(tag);
  }
}

void main() {
  late _FakeUserApi api;
  late UserModel model;

  setUp(() {
    api = _FakeUserApi();
    model = UserModel(WeakReference<FFI>(_FakeFFI()), api: api);
  });

  test('late old success after login B does not overwrite B', () async {
    final response = Completer<http.Response>();
    final started = Completer<void>();
    api.onPost = (uri, headers, body) {
      if (!started.isCompleted) started.complete();
      return response.future;
    };
    final refresh = model.refreshCurrentUser();
    await started.future;

    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));

    response.complete(http.Response(
        jsonEncode({'name': 'alice', 'display_name': 'Alice', 'status': 1}),
        200));
    await refresh;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
    expect(api.updateOtherCalls, 0);
  });

  test('late old 401 after login B does not clear B', () async {
    final response = Completer<http.Response>();
    final started = Completer<void>();
    api.onPost = (uri, headers, body) {
      if (!started.isCompleted) started.complete();
      return response.future;
    };
    final refresh = model.refreshCurrentUser();
    await started.future;

    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));

    response.complete(
        http.Response('{"error":"invalid or expired session"}', 401));
    await refresh;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
  });

  test('refresh A response during login B transition is ignored', () async {
    final refreshResponse = Completer<http.Response>();
    final refreshStarted = Completer<void>();
    api.onPost = (uri, headers, body) {
      if (!refreshStarted.isCompleted) refreshStarted.complete();
      return refreshResponse.future;
    };
    final refresh = model.refreshCurrentUser();
    await refreshStarted.future;

    api.userInfoGate = Completer<void>();
    api.userInfoWriteStarted = Completer<void>();
    final login = model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    await api.userInfoWriteStarted!.future;
    expect(api.storage['access_token'], 'token-a');

    refreshResponse.complete(
        http.Response(jsonEncode({'name': 'alice', 'status': 1}), 200));
    await refresh;
    expect(api.updateOtherCalls, 0);
    expect(model.userName.value, 'alice');

    api.userInfoGate!.complete();
    await login;
    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(model.userName.value, 'bob');
  });

  test('login commit sets identity, token, storage and rebinds models',
      () async {
    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(model.userName.value, 'bob');
    expect(api.reboundTokens, ['', 'token-b']);
    expect(api.resetOtherCalls, 0);
  });

  test('new login during async reset is committed after old reset', () async {
    api.clearTokenGate = Completer<void>();
    final reset = model.resetIfTokenCurrent('token-a', resetOther: true);
    await Future<void>.delayed(Duration.zero);

    final login = model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    api.clearTokenGate!.complete();
    await Future.wait([reset, login]);

    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 1);
    expect(api.reboundTokens, ['', '', 'token-b']);
  });

  test('old reset queued after new login does not clear B', () async {
    final login = model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    final oldReset = model.resetIfTokenCurrent('token-a', resetOther: true);
    await Future.wait([login, oldReset]);

    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
    expect(api.reboundTokens, ['', 'token-b']);
  });

  test('stale resetIfTokenCurrent ignores a newer token', () async {
    api.storage['access_token'] = 'token-b';
    api.storage['user_info'] = '{"name":"bob"}';
    await model.resetIfTokenCurrent('token-a', resetOther: true);
    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(api.resetOtherCalls, 0);
  });

  test('logout waiting for API server does not revoke or clear new login B',
      () async {
    api.getApiServerGate = Completer<void>();
    final logout = model.logOut();
    await Future<void>.delayed(Duration.zero);

    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    api.getApiServerGate!.complete();
    await logout;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.postHeaders, isEmpty);
    expect(api.resetOtherCalls, 0);
    expect(api.reboundTokens.last, 'token-b');
    expect(api.dismissed, ['loading-tag']);
  });

  test('empty-token logout race does not clear new login B', () async {
    api.storage['access_token'] = '';
    api.storage['user_info'] = '{"name":"alice"}';
    api.getApiServerGate = Completer<void>();
    final logout = model.logOut();
    await Future<void>.delayed(Duration.zero);

    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    api.getApiServerGate!.complete();
    await logout;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.postHeaders, isEmpty);
    expect(api.resetOtherCalls, 0);
    expect(api.dismissed, ['loading-tag']);
  });

  test('logout request keeps captured A while login B completes', () async {
    final response = Completer<http.Response>();
    final started = Completer<void>();
    api.onPost = (uri, headers, body) {
      if (!started.isCompleted) started.complete();
      return response.future;
    };
    final logout = model.logOut();
    await started.future;

    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    response.complete(http.Response('{"ok":true}', 200));
    await logout;

    expect(api.postHeaders.single?['Authorization'], 'Bearer token-a');
    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
    expect(api.dismissed, ['loading-tag']);
  });

  test('normal logout sends captured token and clears local session',
      () async {
    api.storage['access_token'] = 'token-c';
    api.storage['user_info'] = '{"name":"carol"}';
    model.userName.value = 'carol';
    await model.logOut();

    expect(api.postHeaders.single?['Authorization'], 'Bearer token-c');
    expect(api.storage['access_token'], isEmpty);
    expect(api.storage['user_info'], isEmpty);
    expect(model.userName.value, isEmpty);
    expect(api.resetOtherCalls, 1);
    expect(api.dismissed, ['loading-tag']);
  });
}
