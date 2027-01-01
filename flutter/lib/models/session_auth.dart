import 'dart:convert';

enum SessionResponseAction { success, invalidSession, transientFailure }

String? sessionErrorMessage(String body) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) {
      final error = decoded['error'];
      if (error is String && error.trim().isNotEmpty) {
        return error.trim();
      }
    }
  } catch (_) {}
  return null;
}

bool isSessionAuthError(String message) {
  const authErrors = {
    'invalid token',
    'missing bearer token',
    'invalid or expired session',
    'session expired',
    'expired session',
    'invalid session',
    'token expired',
    'expired token',
  };
  final normalized = message.trim().toLowerCase().replaceAll(RegExp(r'[.!]+$'), '');
  return authErrors.contains(normalized);
}

SessionResponseAction classifySessionResponse(int statusCode, String body) {
  final error = sessionErrorMessage(body);
  if (statusCode >= 200 && statusCode < 300) {
    if (error == null) {
      return SessionResponseAction.success;
    }
    return isSessionAuthError(error)
        ? SessionResponseAction.invalidSession
        : SessionResponseAction.transientFailure;
  }
  if (statusCode == 401 && error != null && isSessionAuthError(error)) {
    return SessionResponseAction.invalidSession;
  }
  // Only an unambiguous structured API error invalidates the session.
  // Proxy/HTML/plain-text responses and unexpected formats stay transient.
  return SessionResponseAction.transientFailure;
}

bool isInvalidSessionResponse(int? statusCode, String? body) {
  final status = statusCode;
  if (status == null || status != 401 || body == null) {
    return false;
  }
  return classifySessionResponse(status, body) ==
      SessionResponseAction.invalidSession;
}

bool shouldInvalidateSession(String requestToken, String currentToken) {
  return requestToken.isNotEmpty && requestToken == currentToken;
}

class SessionRequest {
  final String token;
  final int generation;

  const SessionRequest({required this.token, required this.generation});
}

class SessionRequestGuard {
  int _generation = 0;

  int get generation => _generation;

  int invalidate() => ++_generation;

  SessionRequest capture(String token) {
    return SessionRequest(token: token, generation: _generation);
  }

  bool isCurrent(SessionRequest request, String currentToken) {
    return request.generation == _generation &&
        request.token.isNotEmpty &&
        request.token == currentToken;
  }
}

class SessionHttpResult {
  final SessionRequest request;
  final int statusCode;
  final String body;

  const SessionHttpResult({
    required this.request,
    required this.statusCode,
    required this.body,
  });

  SessionResponseAction get action =>
      classifySessionResponse(statusCode, body);
}
