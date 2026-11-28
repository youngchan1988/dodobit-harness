# dodobit_harness_client (Dart)

Interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
Zero runtime dependencies: `dart:io HttpClient` + `dart:io WebSocket`;
payloads stay JSON-native (`Map<String, dynamic>` / `List<dynamic>` /
`Uint8List`).

```dart
import 'package:dodobit_harness_client/dodobit_harness_client.dart';

final client = HarnessClient('http://127.0.0.1:31080');
final created = await client.createSession('/path/to/project');
await client.sendMessage(created['sessionId'] as String, '你好');

final stream = await HarnessStream.connect('ws://127.0.0.1:31080/ws');
await stream.waitFor((f) => f['type'] == 'decision-request', timeoutMs: 10000);
```

Every failure is a `HarnessError` (`message`, `status`, `code`) — envelope
`ok:false`, non-2xx responses, and transport errors alike.

## Test

```bash
dart pub get && dart test
HARNESS_SERVICE_URL=http://127.0.0.1:<port> dart run example/conformance.dart
```

Layout: `lib/src/client.dart` (HTTP), `lib/src/stream.dart` (WS),
`lib/src/errors.dart`, `test/` (in-process `HttpServer` mock),
`example/conformance.dart` (live-service scenario).
