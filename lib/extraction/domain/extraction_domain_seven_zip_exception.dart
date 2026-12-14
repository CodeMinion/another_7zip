/// A custom context-specific exception for 7-Zip archive reading and extraction errors.
class SevenZipException implements Exception {
  /// The descriptive error message.
  final String message;

  /// The underlying cause exception, if any.
  final Object? cause;

  /// Creates a new [SevenZipException] with the given [message] and optional [cause].
  SevenZipException(this.message, [this.cause]);

  @override
  String toString() {
    if (cause != null) {
      return 'SevenZipException: $message (Caused by: $cause)';
    }
    return 'SevenZipException: $message';
  }
}

