// HarnessStream — websocket stream client for the harness service
// (sdk/CONTRACT.md §3). Frames are JSON objects with a `type` discriminator.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'errors.dart';

/// A websocket frame: JSON object discriminated by its `type` field.
typedef HarnessFrame = Map<String, dynamic>;

class _Waiter {
  final bool Function(HarnessFrame frame) predicate;
  final Completer<HarnessFrame> _completer = Completer<HarnessFrame>();

  _Waiter(this.predicate);

  bool get completed => _completer.isCompleted;

  Future<HarnessFrame> get future => _completer.future;

  void complete(HarnessFrame frame) {
    if (!_completer.isCompleted) _completer.complete(frame);
  }

  void fail(HarnessError error) {
    if (!_completer.isCompleted) _completer.completeError(error);
  }
}

/// HarnessStream — subscribe to frames, wait for matching ones, ping/pong,
/// close (sdk/CONTRACT.md §3).
class HarnessStream {
  final String url;
  final WebSocket _ws;
  final List<HarnessFrame> _frames = [];
  final Set<void Function(HarnessFrame frame)> _subscribers = {};
  final Set<_Waiter> _waiters = {};
  bool _closed = false;

  HarnessStream._(this.url, this._ws) {
    _ws.listen(
      _onData,
      onError: (Object _) => _handleClose(),
      onDone: _handleClose,
      cancelOnError: true,
    );
  }

  /// Frames received so far (live list — re-read after awaits).
  List<HarnessFrame> get frames => _frames;

  bool get isOpen => !_closed;

  /// Connect to a `ws://…` URL. Connect failures throw
  /// [HarnessError]('websocket connect failed'); a slow handshake throws
  /// [HarnessError]('websocket connect timeout').
  static Future<HarnessStream> connect(String url,
      {int timeoutMs = 10000}) async {
    WebSocket? ws;
    try {
      ws = await WebSocket.connect(url).timeout(
        Duration(milliseconds: timeoutMs),
        onTimeout: () => throw HarnessError('websocket connect timeout'),
      );
      return HarnessStream._(url, ws);
    } on HarnessError {
      _tryClose(ws);
      rethrow;
    } catch (_) {
      _tryClose(ws);
      throw HarnessError('websocket connect failed');
    }
  }

  static void _tryClose(WebSocket? ws) {
    try {
      ws?.close();
    } catch (_) {
      // already dead
    }
  }

  void _onData(dynamic data) {
    String text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      text = utf8.decode(data);
    } else {
      return; // unsupported binary — the service only sends text frames
    }
    HarnessFrame? frame;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) frame = decoded;
    } catch (_) {
      return; // ignore malformed frames, mirroring the host
    }
    if (frame == null) return;
    _frames.add(frame);
    for (final subscriber in _subscribers.toList()) {
      subscriber(frame);
    }
    for (final waiter in _waiters.toList()) {
      if (!waiter.completed && waiter.predicate(frame)) {
        _waiters.remove(waiter);
        waiter.complete(frame);
      }
    }
  }

  void _handleClose() {
    if (_closed) return;
    _closed = true;
    for (final waiter in _waiters.toList()) {
      waiter.fail(HarnessError('websocket closed'));
    }
    _waiters.clear();
  }

  /// Subscribe to every frame (buffered history is NOT replayed); returns an
  /// unsubscribe function.
  void Function() onFrame(void Function(HarnessFrame frame) subscriber) {
    _subscribers.add(subscriber);
    return () => _subscribers.remove(subscriber);
  }

  /// Resolve with the first frame (from [fromIndex], default 0) matching the
  /// predicate, scanning buffered frames first, or throw on timeout.
  Future<HarnessFrame> waitFor(
    bool Function(HarnessFrame frame) predicate, {
    int timeoutMs = 10000,
    int fromIndex = 0,
  }) {
    for (var i = fromIndex; i < _frames.length; i += 1) {
      if (predicate(_frames[i])) return Future.value(_frames[i]);
    }
    final waiter = _Waiter(predicate);
    _waiters.add(waiter);
    final timer = Timer(Duration(milliseconds: timeoutMs), () {
      _waiters.remove(waiter);
      waiter.fail(HarnessError('waitFor timeout after ${timeoutMs}ms'));
    });
    waiter.future.whenComplete(() => timer.cancel());
    return waiter.future;
  }

  /// Send `{"type":"ping"}` and resolve on the next pong.
  Future<void> ping({int timeoutMs = 10000}) async {
    final fromIndex = _frames.length;
    _ws.add(jsonEncode({'type': 'ping'}));
    await waitFor((frame) => frame['type'] == 'pong',
        timeoutMs: timeoutMs, fromIndex: fromIndex);
  }

  /// Close the websocket; pending waiters reject with 'websocket closed'.
  void close() {
    _handleClose();
    _tryClose(_ws);
  }
}
