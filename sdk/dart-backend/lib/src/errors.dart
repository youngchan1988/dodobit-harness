/// Harness ABI failure ({ok:false,error}) or runtime failure.
///
/// The envelope error string doubles as the code, like the TypeScript backend.
class HarnessError implements Exception {
  final String message;

  const HarnessError(this.message);

  String get code => message;

  @override
  String toString() => message;
}
