import 'dart:async';
import 'dart:convert';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:get/get.dart';

import '../common.dart';
import '../utils/http_service.dart' as http;
import 'model.dart';
import 'platform_model.dart';
import 'session_auth.dart';

bool refreshingUser = false;

class UserApi {
  const UserApi();

  bool isDisableAccount() => bind.isDisableAccount();
  String getLocalOption(String key) => bind.mainGetLocalOption(key: key);
  Future<void> setLocalOption(String key, String value) async {
    await bind.mainSetLocalOption(key: key, value: value);
  }

  Future<String> getApiServer() => bind.mainGetApiServer();
  Future<String> getMyId() => bind.mainGetMyId();
  Future<String> getUuid() => bind.mainGetUuid();

  Future<http.Response> post(Uri uri,
      {Map<String, String>? headers, Object? body}) {
    return http.post(uri, headers: headers, body: body);
  }

  void rebindOtherModels(String token) {
    gFFI.abModel.onAuthSessionChanged(token);
    gFFI.groupModel.onAuthSessionChanged(token);
  }

  Future<void> resetOtherModels() async {
    await gFFI.abModel.reset();
    await gFFI.groupModel.reset();
  }

  Future<void> updateOtherModels() => UserModel.updateOtherModels();
  String translateText(String key) => translate(key);
  String showLoading(String text) => gFFI.dialogManager.showLoading(text);
  void dismissByTag(String tag) => gFFI.dialogManager.dismissByTag(tag);
}

class UserModel {
  final RxString userName = ''.obs;
  final RxString displayName = ''.obs;
  final RxString avatar = ''.obs;
  final RxBool isAdmin = false.obs;
  final RxString networkError = ''.obs;
  // True when networkError carries a server-reported error rather than a
  // connectivity failure; netWorkErrorWidget hides the network tip then.
  final RxBool networkErrorFromServer = false.obs;
  bool get isLogin => userName.isNotEmpty;
  String get displayNameOrUserName =>
      displayName.value.trim().isEmpty ? userName.value : displayName.value;
  String get accountLabelWithHandle {
    final username = userName.value.trim();
    if (username.isEmpty) {
      return '';
    }
    final preferred = displayName.value.trim();
    if (preferred.isEmpty || preferred == username) {
      return username;
    }
    return '$preferred (@$username)';
  }

  WeakReference<FFI> parent;
  final UserApi _api;
  Future<void> _authQueue = Future<void>.value();
  int _authGeneration = 0;

  UserModel(this.parent, {UserApi api = const UserApi()}) : _api = api {
    userName.listen((p0) {
      // When user name becomes empty, show login button
      // When user name becomes non-empty:
      //  For _updateLocalUserInfo, network error will be set later
      //  For login success, should clear network error
      networkError.value = '';
    });
  }

  Future<T> _enqueueAuth<T>(Future<T> Function() action) {
    final result = _authQueue.then((_) => action());
    _authQueue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  bool _isCurrentToken(String token) =>
      token.isNotEmpty &&
      _api.getLocalOption('access_token') == token;

  bool _isCurrentAuth(int generation, String token) =>
      generation == _authGeneration && _isCurrentToken(token);

  UserPayload? _parseUserInfoPayload(String? userInfo) {
    if (userInfo == null || userInfo.isEmpty) return null;
    try {
      final decoded = jsonDecode(userInfo);
      if (decoded is Map<String, dynamic>) {
        return UserPayload.fromJson(decoded);
      }
    } catch (e) {
      debugPrint('Failed to parse user info (${e.runtimeType})');
    }
    return null;
  }

  void _applyIdentity(UserPayload user) {
    userName.value = user.name;
    displayName.value = user.displayName;
    avatar.value = user.avatar;
    isAdmin.value = user.isAdmin;
  }

  void _clearIdentity() {
    userName.value = '';
    displayName.value = '';
    avatar.value = '';
    isAdmin.value = false;
  }

  Future<void> refreshCurrentUser() async {
    if (_api.isDisableAccount()) return;
    networkError.value = '';
    networkErrorFromServer.value = false;
    final token = _api.getLocalOption('access_token');
    if (token == '') {
      await _api.updateOtherModels();
      return;
    }
    final authGeneration = _authGeneration;
    bool current() => _isCurrentAuth(authGeneration, token);
    _updateLocalUserInfo();
    final url = await _api.getApiServer();
    final body = {'id': await _api.getMyId(), 'uuid': await _api.getUuid()};
    if (!current()) return;
    if (refreshingUser) return;
    try {
      refreshingUser = true;
      final http.Response response;
      try {
        response = await _api.post(Uri.parse('$url/api/currentUser'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token'
            },
            body: json.encode(body));
      } catch (e) {
        if (current()) {
          networkError.value = e.toString();
        }
        rethrow;
      }
      refreshingUser = false;
      if (!current()) return;
      final status = response.statusCode;
      final responseBody = decode_http_response(response);
      final action = classifySessionResponse(status, responseBody);
      if (action == SessionResponseAction.invalidSession) {
        await resetIfTokenCurrent(token, resetOther: true);
        return;
      }
      if (action != SessionResponseAction.success) {
        final message = sessionErrorMessage(responseBody);
        // A server-reported error hides the check-your-network tip; a proxy or
        // non-JSON failure keeps it.
        networkErrorFromServer.value = message != null;
        if (message != null) {
          throw message;
        }
        throw 'HTTP $status';
      }
      final data = json.decode(responseBody);
      final error = data['error'];
      if (error != null) {
        // The only failure known to come from the server itself, so the
        // check-your-network tip does not apply. Flag before the message is
        // set in the catch below so rebuilds read a consistent pair.
        networkErrorFromServer.value = true;
        throw error;
      }

      final user = UserPayload.fromJson(data);
      await _commitUserProfile(token, authGeneration, user);
    } catch (e) {
      debugPrint('Failed to refreshCurrentUser: $e');
      // Surface failures in the address book / group tabs, which offer a
      // retry. Anything not flagged above -- transport errors, non-JSON or
      // unexpected-schema bodies (e.g. a filter's block page) -- keeps the
      // check-your-network tip.
      if (current() && networkError.value.isEmpty) {
        networkError.value = e.toString();
      }
    } finally {
      refreshingUser = false;
      if (current()) {
        await _api.updateOtherModels();
      }
    }
  }

  static Map<String, dynamic>? getLocalUserInfo() {
    final userInfo = bind.mainGetLocalOption(key: 'user_info');
    return _decodeUserInfo(userInfo);
  }

  static Map<String, dynamic>? _decodeUserInfo(String userInfo) {
    if (userInfo == '') {
      return null;
    }
    try {
      return json.decode(userInfo);
    } catch (e) {
      debugPrint('Failed to get local user info "$userInfo": $e');
    }
    return null;
  }

  _updateLocalUserInfo() {
    final userInfo = _decodeUserInfo(_api.getLocalOption('user_info'));
    if (userInfo != null) {
      userName.value = (userInfo['name'] ?? '').toString();
      displayName.value = (userInfo['display_name'] ?? '').toString();
      avatar.value = (userInfo['avatar'] ?? '').toString();
    }
  }

  Future<void> _commitUserProfile(
      String token, int authGeneration, UserPayload user) {
    return _enqueueAuth(() async {
      if (!_isCurrentAuth(authGeneration, token)) return;
      await _api.setLocalOption('user_info', jsonEncode(user));
      if (!_isCurrentAuth(authGeneration, token)) return;
      if (isWeb) {
        await _api.setLocalOption('verifier', user.verifier ?? '');
        if (!_isCurrentAuth(authGeneration, token)) return;
      }
      if (!_isCurrentAuth(authGeneration, token)) return;
      _applyIdentity(user);
    });
  }

  Future<void> _enqueueReset({
    String? onlyIfToken,
    bool exactToken = false,
    int? expectedGeneration,
    required bool resetOther,
  }) {
    return _enqueueAuth(() async {
      final currentToken = _api.getLocalOption('access_token');
      if (expectedGeneration != null && _authGeneration != expectedGeneration) {
        return;
      }
      if (onlyIfToken != null) {
        if (exactToken) {
          if (currentToken != onlyIfToken) return;
        } else if (!shouldInvalidateSession(onlyIfToken, currentToken)) {
          return;
        }
      }
      final generation = ++_authGeneration;
      _api.rebindOtherModels('');
      bool valid() => generation == _authGeneration;
      if (!valid()) return;
      await _api.setLocalOption('access_token', '');
      if (!valid() || _api.getLocalOption('access_token') != '') return;
      await _api.setLocalOption('user_info', '');
      if (!valid() || _api.getLocalOption('access_token') != '') return;
      if (resetOther) {
        await _api.resetOtherModels();
        if (!valid() || _api.getLocalOption('access_token') != '') return;
      }
      if (!valid()) return;
      _clearIdentity();
    });
  }

  Future<void> reset({bool resetOther = false}) {
    return _enqueueReset(onlyIfToken: null, resetOther: resetOther);
  }

  Future<void> resetIfTokenCurrent(String requestToken,
      {bool resetOther = false}) {
    return _enqueueReset(onlyIfToken: requestToken, resetOther: resetOther);
  }

  Future<void> _resetForLogout(
      String logoutToken, int logoutGeneration,
      {bool resetOther = false}) {
    return _enqueueReset(
      onlyIfToken: logoutToken,
      exactToken: true,
      expectedGeneration: logoutGeneration,
      resetOther: resetOther,
    );
  }

  Future<bool> storeLoginSession({
    required String token,
    String? userInfo,
    UserPayload? user,
    bool Function()? isCurrent,
  }) {
    if (token.trim().isEmpty) {
      return Future<bool>.error(const FormatException('Missing access token'));
    }
    final parsedUser = user ?? _parseUserInfoPayload(userInfo);
    if (parsedUser == null || parsedUser.name.trim().isEmpty) {
      return Future<bool>.error(const FormatException('Incomplete login user'));
    }
    final encodedInfo = jsonEncode(parsedUser);
    return _enqueueAuth(() async {
      bool active() => isCurrent == null || isCurrent();
      if (!active()) return false;
      final generation = ++_authGeneration;
      final previousToken = _api.getLocalOption('access_token');
      final previousUserInfo = _api.getLocalOption('user_info');
      final previousVerifier = _api.getLocalOption('verifier');
      bool valid() => generation == _authGeneration && active();

      Future<void> clearPartial() async {
        try {
          await _api.setLocalOption('access_token', '');
        } catch (_) {}
        try {
          await _api.setLocalOption('user_info', '');
        } catch (_) {}
        if (isWeb) {
          try {
            await _api.setLocalOption('verifier', '');
          } catch (_) {}
        }
        _clearIdentity();
        _api.rebindOtherModels('');
      }

      Future<void> rollback() async {
        try {
          // Keep the token cleared while restoring the profile so no
          // intermediate state pairs one account's token with another's.
          await _api.setLocalOption('access_token', '');
          await _api.setLocalOption('user_info', previousUserInfo);
          if (isWeb) {
            await _api.setLocalOption('verifier', previousVerifier);
          }
          if (previousToken.isNotEmpty) {
            await _api.setLocalOption('access_token', previousToken);
          }
        } catch (_) {
          await clearPartial();
        }
      }

      try {
        if (!valid()) return false;
        // Clear the old token first so a crash/failure never leaves a new
        // profile paired with the previous account token.
        await _api.setLocalOption('access_token', '');
        if (!valid()) {
          await rollback();
          return false;
        }
        await _api.setLocalOption('user_info', encodedInfo);
        if (!valid()) {
          await rollback();
          return false;
        }
        if (isWeb) {
          await _api.setLocalOption('verifier', parsedUser.verifier ?? '');
          if (!valid()) {
            await rollback();
            return false;
          }
        }
        await _api.setLocalOption('access_token', token);
        if (!valid() || _api.getLocalOption('access_token') != token) {
          await rollback();
          return false;
        }
        _applyIdentity(parsedUser);
        _api.rebindOtherModels(token);
        return true;
      } catch (_) {
        await rollback();
        rethrow;
      }
    });
  }

  // update ab and group status
  static Future<void> updateOtherModels() async {
    await Future.wait([
      gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: false),
      gFFI.groupModel.pull()
    ]);
  }

  Future<void> logOut({String? apiServer}) async {
    final tag = _api.showLoading(_api.translateText('Waiting'));
    final logoutToken = _api.getLocalOption('access_token');
    final logoutGeneration = _authGeneration;
    bool unchanged() =>
        logoutGeneration == _authGeneration &&
        _api.getLocalOption('access_token') == logoutToken;
    try {
      final url = apiServer ?? await _api.getApiServer();
      if (logoutToken.isNotEmpty && unchanged()) {
        final authHeaders = {
          'Authorization': 'Bearer $logoutToken',
          'Content-Type': 'application/json'
        };
        final id = await _api.getMyId();
        final uuid = await _api.getUuid();
        if (unchanged()) {
          await _api
              .post(Uri.parse('$url/api/logout'),
                  body: jsonEncode({'id': id, 'uuid': uuid}),
                  headers: authHeaders)
              .timeout(Duration(seconds: 2));
        }
      }
    } catch (e) {
      debugPrint("request /api/logout failed: err=$e");
    } finally {
      await _resetForLogout(logoutToken, logoutGeneration, resetOther: true);
      _api.dismissByTag(tag);
    }
  }

  /// throw [RequestException]
  Future<LoginResponse> login(LoginRequest loginRequest) async {
    final url = await bind.mainGetApiServer();
    final resp = await http.post(Uri.parse('$url/api/login'),
        body: jsonEncode(loginRequest.toJson()));

    final Map<String, dynamic> body;
    try {
      body = jsonDecode(decode_http_response(resp));
    } catch (e) {
      debugPrint("login: jsonDecode resp body failed: ${e.toString()}");
      if (resp.statusCode != 200) {
        BotToast.showText(
            contentColor: Colors.red, text: 'HTTP ${resp.statusCode}');
      }
      rethrow;
    }
    if (resp.statusCode != 200) {
      throw RequestException(resp.statusCode, body['error'] ?? '');
    }
    if (body['error'] != null) {
      throw RequestException(0, body['error']);
    }

    return getLoginResponseFromAuthBody(body);
  }

  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body) {
    final LoginResponse loginResponse;
    try {
      loginResponse = LoginResponse.fromJson(body);
    } catch (e) {
      debugPrint('login: invalid LoginResponse (${e.runtimeType})');
      rethrow;
    }

    return loginResponse;
  }

  /// Throws on network failures, non-success responses, and invalid response
  /// data. Returns an empty list when no API server is configured or a
  /// successful response contains no third-party login options.
  static Future<List<dynamic>> queryOidcLoginOptions() async {
    final url = await bind.mainGetApiServer();
    if (url.trim().isEmpty) return [];
    final resp = await http.get(Uri.parse('$url/api/login-options'));
    const successStatusCodeStart = 200;
    const successStatusCodeEnd = 300;
    if (resp.statusCode < successStatusCodeStart ||
        resp.statusCode >= successStatusCodeEnd) {
      throw RequestException(
          resp.statusCode, resp.reasonPhrase ?? 'Request failed');
    }
    final List<String> ops = [];
    for (final item in jsonDecode(resp.body)) {
      ops.add(item as String);
    }
    for (final item in ops) {
      if (item.startsWith('common-oidc/')) {
        return jsonDecode(item.substring('common-oidc/'.length));
      }
    }
    return ops
        .where((item) => item.startsWith('oidc/'))
        .map((item) => {'name': item.substring('oidc/'.length)})
        .toList();
  }
}
