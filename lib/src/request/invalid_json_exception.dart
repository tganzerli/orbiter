/// Thrown by `Request.readAsJson` when the body is not valid UTF-8 JSON.
///
/// The default error handler answers it with `400 Bad Request`. It is a
/// [FormatException], with the [message], [source] and [offset] of the decoder.
final class InvalidJsonException implements FormatException {
  /// Creates the exception from the failure reported by the decoder.
  const InvalidJsonException(this.message, [this.source, this.offset]);

  @override
  final String message;

  @override
  final Object? source;

  @override
  final int? offset;

  /// The text of the matching [FormatException] (position and excerpt of the
  /// source included), under this class name.
  @override
  String toString() {
    final text = FormatException(message, source, offset).toString();
    return text.replaceFirst('FormatException', 'InvalidJsonException');
  }
}
