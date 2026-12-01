// 原生平台(iOS/Android/桌面)实现:dart:io HttpClient。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'http_fn.dart';

HttpFn platformHttp({required String baseUrl, required String token}) {
  return (method, path, body) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client
          .openUrl(method, Uri.parse('$baseUrl$path'))
          .timeout(const Duration(seconds: 10));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body is RawBody) {
        // 分块上传:二进制块体原样发,不包 JSON
        req.headers.set(HttpHeaders.contentTypeHeader, body.contentType);
        req.add(body.bytes);
      } else if (body != null) {
        // 无 body 的 DELETE/GET 不能带 application/json,Fastify 会 400
        // (FST_ERR_CTP_EMPTY_JSON_BODY)
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.add(utf8.encode(jsonEncode(body)));
      }
      // 原始块体(4MiB):慢速网络下发送+响应可能远超 JSON 默认的 10s/20s;
      // 超时由上层 _call 按操作区分(单块 60s),传输层只给宽裕上限 70s。
      final raw = body is RawBody;
      final res = await req.close().timeout(Duration(seconds: raw ? 70 : 10));
      final text =
          await res.transform(utf8.decoder).join().timeout(Duration(seconds: raw ? 70 : 20));
      if (res.statusCode >= 300) {
        throw ZApiException(
          text.isEmpty ? res.reasonPhrase : text,
          status: res.statusCode,
          // 401 = 令牌失效:此前全落 server,「令牌失效请重新登录」文案与自动登出永不触发(审计 #5)
          kind: res.statusCode == 401 ? ApiErrorKind.auth : ApiErrorKind.server,
        );
      }
      return text.isEmpty ? null : jsonDecode(text);
    } on TimeoutException {
      // finally 里 force close 会掐掉底层 socket,不会留悬挂连接
      throw const ZApiException('服务器没有响应(超时)');
    } finally {
      client.close(force: true);
    }
  };
}
