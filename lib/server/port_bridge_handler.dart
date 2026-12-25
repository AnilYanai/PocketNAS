import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';

import '../core/extension_registry.dart';

/// Proxies `/ext/bridge/<bridgeId>/...` requests to local services on `127.0.0.1`.
class PortBridgeHandler {
  /// Creates a [PortBridgeHandler] backed by an [ExtensionRegistry].
  PortBridgeHandler(this._registry);

  final ExtensionRegistry _registry;

  static const Set<String> _hopByHopHeaders = <String>{
    'connection',
    'keep-alive',
    'proxy-authenticate',
    'proxy-authorization',
    'te',
    'trailer',
    'transfer-encoding',
    'upgrade',
    'host',
  };

  /// Handles `ALL /ext/bridge/<bridgeId>` or `/ext/bridge/<bridgeId>/<rest>`.
  Future<Response> handleProxy(
    Request request,
    String bridgeId, [
    String rest = '',
  ]) async {
    if (!_registry.isEnabled(PocketExtensionId.portBridge)) {
      return Response(
        HttpStatus.serviceUnavailable,
        body: jsonEncode(<String, String>{
          'error': 'Local Port Bridge extension is disabled on this host.',
        }),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    final rule = _registry.bridges.cast<PortBridgeRule?>().firstWhere(
          (r) => r!.id == bridgeId && r.enabled,
          orElse: () => null,
        );

    if (rule == null) {
      return Response.notFound(
        jsonEncode(<String, String>{
          'error': 'No active bridge rule found for "$bridgeId".',
        }),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    final normalizedPath = rest.isEmpty ? '/' : '/$rest';
    final queryMap = Map<String, String>.from(request.url.queryParameters)
      ..remove('token')
      ..remove('auth');

    final targetUri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: rule.targetPort,
      path: normalizedPath,
      queryParameters: queryMap.isEmpty ? null : queryMap,
    );

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final upstreamReq = await client.openUrl(request.method, targetUri);
      upstreamReq.followRedirects = false;

      request.headers.forEach((name, value) {
        final lower = name.toLowerCase();
        if (_hopByHopHeaders.contains(lower) ||
            lower == 'x-room-token' ||
            lower == 'authorization' ||
            lower == 'cookie') {
          return;
        }
        upstreamReq.headers.set(name, value);
      });

      if (request.method != 'GET' && request.method != 'HEAD') {
        await for (final chunk in request.read()) {
          upstreamReq.add(chunk);
        }
      }

      final upstreamResp = await upstreamReq.close();
      final responseHeaders = <String, Object>{};
      upstreamResp.headers.forEach((name, values) {
        if (_hopByHopHeaders.contains(name.toLowerCase())) return;
        responseHeaders[name] = values.length == 1 ? values.first : values;
      });

      return Response(
        upstreamResp.statusCode,
        body: upstreamResp,
        headers: responseHeaders,
      );
    } on SocketException catch (e) {
      return Response(
        HttpStatus.badGateway,
        body: jsonEncode(<String, String>{
          'error':
              'Bridged local service on port ${rule.targetPort} unreachable: ${e.message}',
        }),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    } finally {
      client.close(force: false);
    }
  }
}
