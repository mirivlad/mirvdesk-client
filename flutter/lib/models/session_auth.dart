import 'dart:convert';

enum SessionResponseAction { success, invalidSession, transientFailure }

const Duration sessionRenewalInterval = Duration(hours: 12);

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
      return null;
    }
  } catch (_) {}
  if (trimmed.length <= 256 &&
      !trimmed.startsWith('<') &&
      !trimmed.contains('\n')) {
    return trimmed;
  }
  return null;
}

bool isSessionAuthError(String message) {
  final text = message.toLowerCase();
  return text.contains('invalid token') ||
      text.contains('missing bearer') ||
      text.contains('invalid or expired session') ||
      text.contains('session expired') ||
      text.contains('expired session') ||
      text.contains('invalid session') ||
      text.contains('token expired') ||
      text.contains('expired token') ||
      text.contains('unauthorized') ||
      text.contains('unauthenticated') ||
      text.contains('authentication required') ||
      text.contains('not authenticated') ||
      text.contains('login required') ||
      text.contains('please login') ||
      text.contains('not logged in');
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
  // Non-JSON 401 responses usually come from a reverse proxy, WAF or a
  // temporary gateway problem; keep the stored session for a retry.
  return SessionResponseAction.transientFailure;
}

bool isInvalidSessionResponse(int? statusCode, String? body) {
  final status = statusCode;
  if (status == null || status != 401) {
    return false;
  }
  if (body == null) {
    return true;
  }
  return classifySessionResponse(status, body) ==
      SessionResponseAction.invalidSession;
}

bool shouldInvalidateSession(String requestToken, String currentToken) {
  return requestToken.isNotEmpty && requestToken == currentToken;
}
