// Adapter error type (sdk/CONTRACT.md §1).

/// Any adapter failure: transport problems, non-2xx responses, and 2xx
/// envelopes with `ok: false`.
class HarnessError implements Exception {
  /// The failure message (envelope error, or a transport/status fallback).
  final String message;

  /// HTTP status when the failure came from a completed response.
  final int? status;

  /// The envelope `error` code when the service answered with one.
  final String? code;

  HarnessError(this.message, {this.status, this.code});

  @override
  String toString() => 'HarnessError: $message';
}
