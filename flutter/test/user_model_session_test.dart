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
  Future<http.Response> Function(
      Uri uri, Map<String, String>? headers, Object? body)? onPost;
  int resetOtherCalls = 0;
  int updateOtherCalls = 0;
  final List<String> dismissed = [];
  String? shownLoading;
  final List<String> posts = [];

  @override
  bool isDisableAccount() => disabled;

  @override
  String getLocalOption(String key) => storage[key] ?? '';

  @override
  Future<void> setLocalOption(String key, String value) async {
    if (key == 'access_token' && value.isEmpty && clearTokenGate != null) {
      await clearTokenGate!.future;
    }
    storage[key] = value;
  }

  @override
  Future<String> getApiServer() async => 'https://api.test';

  @override
  Future<String> getMyId() async => 'id-1';

  @override
  Future<String> getUuid() async => 'uuid-1';

  @override
  Future<http.Response> post(Uri uri,
      {Map<String, String>? headers, Object? body}) {
    posts.add(uri.path);
    if (onPost != null) {
      return onPost!(uri, headers, body);
    }
    return Future.value(http.Response('{}', 200));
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

Map<String, dynamic> _loginBody(String token, String name) => {
      'type': 'access_token',
      'access_token': token,
      'user': {'name': name, 'display_name': name, 'status': 1}
    };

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

    model.getLoginResponseFromAuthBody(_loginBody('token-b', 'bob'));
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

    model.getLoginResponseFromAuthBody(_loginBody('token-b', 'bob'));
    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));

    response.complete(
        http.Response('{"error":"invalid or expired session"}', 401));
    await refresh;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
  });

  test('new login during async reset is not cleared by old reset', () async {
    api.clearTokenGate = Completer<void>();
    final reset = model.resetIfTokenCurrent('token-a', resetOther: true);
    await Future<void>.delayed(Duration.zero);

    model.getLoginResponseFromAuthBody(_loginBody('token-b', 'bob'));
    final login = model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    api.clearTokenGate!.complete();
    await Future.wait([reset, login]);

    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
  });

  test('old reset queued after new login does not clear B', () async {
    final login = model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    final oldReset = model.resetIfTokenCurrent('token-a', resetOther: true);
    await Future.wait([login, oldReset]);

    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(api.resetOtherCalls, 0);
  });

  test('stale resetIfTokenCurrent ignores a newer token', () async {
    api.storage['access_token'] = 'token-b';
    api.storage['user_info'] = '{"name":"bob"}';
    await model.resetIfTokenCurrent('token-a', resetOther: true);
    expect(api.storage['access_token'], 'token-b');
    expect(api.storage['user_info'], contains('bob'));
    expect(api.resetOtherCalls, 0);
  });

  test('logout during new login keeps B; normal logout clears A', () async {
    final response = Completer<http.Response>();
    final started = Completer<void>();
    api.onPost = (uri, headers, body) {
      if (uri.path == '/api/logout' && !started.isCompleted) {
        started.complete();
      }
      return response.future;
    };
    final logout = model.logOut();
    await started.future;

    model.getLoginResponseFromAuthBody(_loginBody('token-b', 'bob'));
    await model.storeLoginSession(
        token: 'token-b', userInfo: jsonEncode({'name': 'bob'}));
    response.complete(http.Response('{"ok":true}', 200));
    await logout;

    expect(api.storage['access_token'], 'token-b');
    expect(model.userName.value, 'bob');
    expect(api.resetOtherCalls, 0);
    expect(api.dismissed, ['loading-tag']);

    api.onPost = null;
    api.storage['access_token'] = 'token-c';
    api.storage['user_info'] = '{"name":"carol"}';
    model.userName.value = 'carol';
    await model.logOut();
    expect(api.storage['access_token'], isEmpty);
    expect(api.storage['user_info'], isEmpty);
    expect(model.userName.value, isEmpty);
    expect(api.resetOtherCalls, 1);
  });
}
