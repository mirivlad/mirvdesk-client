import 'dart:convert';

import 'package:flutter_hbb/models/session_auth.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSessionServer {
  DateTime now;
  Duration ttl = const Duration(days: 30);
  String? _token;
  DateTime? _expiresAt;
  bool revoked = false;
  bool unavailable = false;
  int _nextToken = 1;

  _FakeSessionServer(this.now);

  String login() {
    _token = 'token-${_nextToken++}';
    _expiresAt = now.add(ttl);
    revoked = false;
    return _token!;
  }

  void revoke() {
    revoked = true;
  }

  ({int status, String body}) currentUser(String token) {
    if (unavailable) {
      throw StateError('network unavailable');
    }
    if (revoked ||
        token != _token ||
        _expiresAt == null ||
        !_expiresAt!.isAfter(now)) {
      return (status: 401, body: '{"error":"invalid or expired session"}');
    }
    _expiresAt = now.add(ttl);
    return (
      status: 200,
      body: jsonEncode({
        'name': 'vladimir',
        'display_name': 'Vladimir',
        'status': 1,
      }),
    );
  }
}

Future<void> _refreshClient(
    _FakeSessionServer server, Map<String, String> storage) async {
  final token = storage['access_token'] ?? '';
  if (token.isEmpty) {
    return;
  }
  final response = server.currentUser(token);
  final action = classifySessionResponse(response.status, response.body);
  if (action == SessionResponseAction.invalidSession &&
      shouldInvalidateSession(token, storage['access_token'] ?? '')) {
    storage.clear();
  } else if (action == SessionResponseAction.success) {
    storage['user_info'] = response.body;
  }
}

void main() {
  test('classifies only unambiguous structured auth failures', () {
    expect(
      classifySessionResponse(
          200, '{"name":"vladimir","display_name":"Vladimir"}'),
      SessionResponseAction.success,
    );
    expect(
      classifySessionResponse(
          401, '{"error":"invalid or expired session"}'),
      SessionResponseAction.invalidSession,
    );
    expect(
      classifySessionResponse(401, '{"error":"Invalid token"}'),
      SessionResponseAction.invalidSession,
    );
    expect(
      classifySessionResponse(401, '{"error":"missing bearer token"}'),
      SessionResponseAction.invalidSession,
    );
    expect(
      classifySessionResponse(200, '{"error":"Invalid token"}'),
      SessionResponseAction.invalidSession,
    );
    expect(
      classifySessionResponse(401, 'Unauthorized'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(401, '{"error":"Unauthorized"}'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(401, '<html>Unauthorized proxy page</html>'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(401, ''),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(400, '{"error":"bad request"}'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(502, '<html>Bad gateway</html>'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(503, '{"error":"temporarily unavailable"}'),
      SessionResponseAction.transientFailure,
    );
    expect(
      classifySessionResponse(401, '{"error":"Admin required!"}'),
      SessionResponseAction.transientFailure,
    );
    expect(isInvalidSessionResponse(401, null), isFalse);
    expect(isInvalidSessionResponse(401, 'Unauthorized'), isFalse);
    expect(isInvalidSessionResponse(400, '{"error":"Invalid token"}'),
        isFalse);
  });

  test('stale auth failures do not clear a newer session token', () {
    expect(shouldInvalidateSession('token-a', 'token-a'), isTrue);
    expect(shouldInvalidateSession('token-a', 'token-b'), isFalse);
    expect(shouldInvalidateSession('', ''), isFalse);
    expect(shouldInvalidateSession('', 'token-a'), isFalse);
  });

  test('session error parsing requires a structured JSON error', () {
    expect(sessionErrorMessage('{"error":" invalid token "}'), 'invalid token');
    expect(sessionErrorMessage('Unauthorized'), isNull);
    expect(sessionErrorMessage('{"error":42}'), isNull);
    expect(sessionErrorMessage('<html>blocked</html>'), isNull);
    expect(sessionErrorMessage(''), isNull);
  });

  test('request guard attaches results to one generation and token', () {
    final guard = SessionRequestGuard();
    final oldRequest = guard.capture('token-a');
    expect(guard.isCurrent(oldRequest, 'token-a'), isTrue);
    expect(guard.isCurrent(oldRequest, 'token-b'), isFalse);

    guard.invalidate();
    expect(guard.isCurrent(oldRequest, 'token-a'), isFalse);
    final newRequest = guard.capture('token-a');
    expect(guard.isCurrent(newRequest, 'token-a'), isTrue);
    expect(guard.isCurrent(newRequest, 'token-b'), isFalse);
  });

  test('concurrent refreshes keep the same valid session', () async {
    final now = DateTime.utc(2027, 1, 1);
    final server = _FakeSessionServer(now);
    final storage = <String, String>{'access_token': server.login()};
    await Future.wait([
      _refreshClient(server, storage),
      _refreshClient(server, storage),
      _refreshClient(server, storage),
    ]);
    expect(storage['access_token'], startsWith('token-'));
    expect(storage['user_info'], contains('vladimir'));
  });

  test('simulates expiry, restart, outage, revocation and stale responses',
      () async {
    var now = DateTime.utc(2027, 1, 1);
    final server = _FakeSessionServer(now);
    final storage = <String, String>{};
    storage['access_token'] = server.login();
    storage['user_info'] = '{"name":"vladimir"}';

    // Real activity (not a background keepalive) slides the 30-day idle expiry.
    now = now.add(const Duration(days: 10));
    server.now = now;
    await _refreshClient(server, storage);
    expect(storage['access_token'], startsWith('token-'));

    // Client restart keeps the stored session and renews it on activity.
    now = now.add(const Duration(days: 20));
    server.now = now;
    await _refreshClient(server, storage);
    expect(storage['access_token'], startsWith('token-'));

    // Temporary outage preserves the token for a later retry.
    now = now.add(const Duration(hours: 1));
    server.now = now;
    server.unavailable = true;
    await expectLater(_refreshClient(server, storage), throwsStateError);
    expect(storage['access_token'], startsWith('token-'));
    server.unavailable = false;
    await _refreshClient(server, storage);
    expect(storage['access_token'], startsWith('token-'));

    // A stale 401 from a previous session cannot clear a newly logged-in one.
    final oldToken = storage['access_token']!;
    storage['access_token'] = server.login();
    final staleResponse = server.currentUser(oldToken);
    expect(
      classifySessionResponse(staleResponse.status, staleResponse.body),
      SessionResponseAction.invalidSession,
    );
    expect(
      shouldInvalidateSession(oldToken, storage['access_token']!),
      isFalse,
    );

    // Idle beyond the sliding TTL without real activity is a real invalid session.
    now = now.add(const Duration(days: 30, seconds: 1));
    server.now = now;
    await _refreshClient(server, storage);
    expect(storage, isEmpty);

    // Explicit revocation also invalidates immediately.
    storage['access_token'] = server.login();
    server.revoke();
    await _refreshClient(server, storage);
    expect(storage, isEmpty);
  });
}
