// Minimal in-process mock of the harness host for adapter unit tests.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A recorded request against the mock.
class MockRequest {
  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, String> headers; // lowercased header names
  final List<int> body;

  MockRequest({
    required this.method,
    required this.path,
    required this.query,
    required this.headers,
    required this.body,
  });
}

/// A canned reply: a JSON body (default) or raw bytes.
class MockReply {
  final int status;
  final Object? json;
  final List<int>? bytes;

  MockReply({required this.status, this.json, this.bytes});
}

/// Start a mock service. `route(method, path)` maps a request to a canned
/// reply; unmatched requests answer 404 with the standard no-route envelope.
class MockServer {
  final HttpServer _server;
  final MockReply? Function(String method, String path) route;
  final requests = <MockRequest>[];

  MockServer._(this._server, this.route) {
    _server.listen((request) {
      unawaited(_handle(request));
    });
  }

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest req) async {
    final body = BytesBuilder();
    await for (final chunk in req) {
      body.add(chunk);
    }
    final headers = <String, String>{};
    req.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
    final request = MockRequest(
      method: req.method,
      path: req.uri.path,
      query: req.uri.queryParameters,
      headers: headers,
      body: body.takeBytes(),
    );
    requests.add(request);
    final reply = route(request.method, request.path);
    final res = req.response;
    if (reply == null) {
      res.statusCode = 404;
      res.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      res.write(jsonEncode({
        'ok': false,
        'error': 'no route: ${request.method} ${request.path}'
      }));
      await res.close();
      return;
    }
    res.statusCode = reply.status;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    if (reply.bytes != null) {
      res.add(reply.bytes!);
    } else {
      res.write(jsonEncode(reply.json));
    }
    await res.close();
  }

  Future<void> close() async {
    await _server.close(force: true);
  }
}

Future<MockServer> startMock(
  MockReply? Function(String method, String path) route,
) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  return MockServer._(server, route);
}
