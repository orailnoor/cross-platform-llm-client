/// Base class for everything the SDK throws.
class PrivateLmException implements Exception {
  const PrivateLmException(this.message, {this.cause});

  final String message;

  /// The original error, when this wraps one.
  final Object? cause;

  @override
  String toString() => cause == null
      ? '$runtimeType: $message'
      : '$runtimeType: $message ($cause)';
}

/// The server answered with a non-2xx status.
class PrivateLmApiException extends PrivateLmException {
  const PrivateLmApiException(
    this.statusCode,
    String message, {
    this.body,
    super.cause,
  }) : super(message);

  final int statusCode;

  /// Raw response body, if any.
  final String? body;

  /// 401/403 means the API key is missing or wrong.
  bool get isUnauthorized => statusCode == 401 || statusCode == 403;

  /// 429 means the model is busy with another request.
  bool get isBusy => statusCode == 429;

  @override
  String toString() => 'PrivateLmApiException($statusCode): $message';
}

/// The server could not be reached (wrong URL, server stopped, offline).
class PrivateLmConnectionException extends PrivateLmException {
  const PrivateLmConnectionException(super.message, {super.cause});
}
