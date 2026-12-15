import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Error raised during MCP OAuth 2.1 discovery, dynamic registration, callback
/// validation, or token exchange/refresh.
class McpOAuthException implements Exception {
  const McpOAuthException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Pure-Dart FIPS 180-4 SHA-256 implementation (avoids adding pub dependencies
/// solely for PKCE S256 code challenges).
Uint8List sha256Bytes(List<int> input) {
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  final msgLen = input.length;
  final bitLen = msgLen * 8;
  final padLen = ((56 - ((msgLen + 1) % 64)) + 64) % 64;
  final totalLen = msgLen + 1 + padLen + 8;
  final data = Uint8List(totalLen);
  data.setRange(0, msgLen, input);
  data[msgLen] = 0x80;
  final bd = ByteData.sublistView(data);
  // Big-endian 64-bit bit length
  bd.setUint32(totalLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff);
  bd.setUint32(totalLen - 4, bitLen & 0xffffffff);

  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  final w = Uint32List(64);
  for (var offset = 0; offset < totalLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(offset + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;

    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final out = Uint8List(32);
  final outBd = ByteData.sublistView(out);
  outBd.setUint32(0, h0);
  outBd.setUint32(4, h1);
  outBd.setUint32(8, h2);
  outBd.setUint32(12, h3);
  outBd.setUint32(16, h4);
  outBd.setUint32(20, h5);
  outBd.setUint32(24, h6);
  outBd.setUint32(28, h7);
  return out;
}

/// Encodes [bytes] as unpadded URL-safe Base64 (RFC 7636).
String base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// Generates a cryptographically secure PKCE `code_verifier` (RFC 7636).
String generatePkceVerifier({int length = 64}) {
  const chars =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < length; i++) {
    buf.write(chars[rng.nextInt(chars.length)]);
  }
  return buf.toString();
}

/// Computes the PKCE `S256` `code_challenge` for [codeVerifier].
String computePkceS256Challenge(String codeVerifier) =>
    base64UrlNoPad(sha256Bytes(ascii.encode(codeVerifier)));

/// Generates a random opaque OAuth `state` parameter.
String generateOAuthState({int byteLength = 24}) {
  final rng = Random.secure();
  final bytes = Uint8List.fromList(
    List<int>.generate(byteLength, (_) => rng.nextInt(256)),
  );
  return base64UrlNoPad(bytes);
}

/// Parses RFC 6750 / RFC 9728 `WWW-Authenticate` key/value attributes.
Map<String, String> parseWwwAuthenticateParams(String header) {
  final out = <String, String>{};
  final quoted = RegExp(r'([a-zA-Z0-9_-]+)\s*=\s*"((?:[^"\\]|\\.)*)"');
  for (final m in quoted.allMatches(header)) {
    final key = m.group(1)!.toLowerCase();
    final val = m.group(2)!.replaceAll(r'\"', '"').replaceAll(r'\\', r'\');
    out[key] = val;
  }
  final unquoted = RegExp(r'([a-zA-Z0-9_-]+)\s*=\s*([^\s,"]+)');
  for (final m in unquoted.allMatches(header)) {
    final key = m.group(1)!.toLowerCase();
    out.putIfAbsent(key, () => m.group(2)!);
  }
  return out;
}

/// Discovered OAuth 2.1 endpoints for a remote MCP server.
class McpOAuthMetadata {
  const McpOAuthMetadata({
    required this.serverUrl,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.registrationEndpoint = '',
    this.resource = '',
    this.issuer = '',
    this.scope = '',
  });

  final String serverUrl;
  final String authorizationEndpoint;
  final String tokenEndpoint;
  final String registrationEndpoint;
  final String resource;
  final String issuer;
  final String scope;
}

/// Stored OAuth token record matching `agy` CLI's
/// `~/.gemini/antigravity-cli/mcp_oauth_tokens.json` schema.
class McpOAuthTokenRecord {
  const McpOAuthTokenRecord({
    required this.serverUrl,
    required this.accessToken,
    this.refreshToken = '',
    this.tokenType = 'Bearer',
    this.expiry,
    this.scope = '',
    this.clientId = '',
    this.clientSecret = '',
    this.tokenUrl = '',
    this.resource = '',
  });

  factory McpOAuthTokenRecord.fromAgyJson(
    String serverUrl,
    Map<Object?, Object?> json,
  ) {
    final tokenNode = json['token'] is Map ? json['token'] as Map : json;
    final expiryRaw =
        (tokenNode['expiry'] as String? ?? tokenNode['expires_at'] as String?)
            ?.trim();
    DateTime? parsedExpiry;
    if (expiryRaw != null && expiryRaw.isNotEmpty) {
      parsedExpiry = DateTime.tryParse(expiryRaw)?.toUtc();
    }
    return McpOAuthTokenRecord(
      serverUrl: serverUrl,
      clientId:
          (json['client_id'] as String? ?? json['clientId'] as String? ?? '')
              .trim(),
      clientSecret:
          (json['client_secret'] as String? ??
                  json['clientSecret'] as String? ??
                  '')
              .trim(),
      tokenUrl:
          (json['token_url'] as String? ?? json['tokenUrl'] as String? ?? '')
              .trim(),
      resource: (json['resource'] as String? ?? '').trim(),
      accessToken:
          (tokenNode['access_token'] as String? ??
                  tokenNode['accessToken'] as String? ??
                  '')
              .trim(),
      refreshToken:
          (tokenNode['refresh_token'] as String? ??
                  tokenNode['refreshToken'] as String? ??
                  '')
              .trim(),
      tokenType:
          (tokenNode['token_type'] as String? ??
                  tokenNode['tokenType'] as String? ??
                  'Bearer')
              .trim(),
      expiry: parsedExpiry,
      scope: (tokenNode['scope'] as String? ?? '').trim(),
    );
  }

  final String serverUrl;
  final String accessToken;
  final String refreshToken;
  final String tokenType;
  final DateTime? expiry;
  final String scope;
  final String clientId;
  final String clientSecret;
  final String tokenUrl;
  final String resource;

  bool get hasAccessToken => accessToken.trim().isNotEmpty;

  bool get hasRefreshToken => refreshToken.trim().isNotEmpty;

  bool get isExpired =>
      expiry != null && DateTime.now().toUtc().isAfter(expiry!);

  bool get needsRefresh =>
      expiry != null &&
      DateTime.now().toUtc().add(const Duration(minutes: 5)).isAfter(expiry!);

  String get authorizationHeader {
    final scheme = tokenType.trim().isEmpty ? 'Bearer' : tokenType.trim();
    return '$scheme $accessToken';
  }

  Map<String, Object?> toAgyJson() => <String, Object?>{
    if (clientId.isNotEmpty) 'client_id': clientId,
    if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
    if (tokenUrl.isNotEmpty) 'token_url': tokenUrl,
    if (resource.isNotEmpty) 'resource': resource,
    'token': <String, Object?>{
      'access_token': accessToken,
      if (refreshToken.isNotEmpty) 'refresh_token': refreshToken,
      'token_type': tokenType.isEmpty ? 'Bearer' : tokenType,
      if (expiry != null) 'expiry': expiry!.toUtc().toIso8601String(),
      if (scope.isNotEmpty) 'scope': scope,
    },
  };
}

/// Canonical key written into `~/.gemini/config/mcp_config.json` for a plugin's
/// MCP server override. Keeps `<pluginId>` clean when `serverKey == pluginId`
/// (e.g. `cloudflare`) and namespaces `<pluginId>_<serverKey>` otherwise.
String pluginMcpOverrideKey(String pluginId, String serverKey) {
  final cleanPlugin = pluginId.trim();
  final cleanServer = serverKey.trim();
  if (cleanServer.isEmpty) return cleanPlugin;
  if (cleanPlugin.isEmpty ||
      cleanServer.toLowerCase() == cleanPlugin.toLowerCase()) {
    return cleanServer;
  }
  return '${cleanPlugin}_$cleanServer';
}

/// Path to `agy` CLI's MCP OAuth token store under [homePath].
String mcpOAuthTokensPathForHome(String homePath) {
  final clean = homePath.trim().replaceAll(RegExp(r'/+$'), '');
  if (clean.isEmpty) return '';
  return '$clean/.gemini/antigravity-cli/mcp_oauth_tokens.json';
}

bool _isAllowedOAuthEndpoint(Uri uri, {required bool allowLoopbackHttp}) {
  if (uri.scheme == 'https') return true;
  if (allowLoopbackHttp && uri.scheme == 'http') {
    final host = uri.host.toLowerCase();
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }
  return false;
}

/// Performs MCP OAuth 2.1 discovery (RFC 9728 Protected Resource Metadata +
/// RFC 8414 / OIDC Authorization Server Metadata) for [serverUrl].
Future<McpOAuthMetadata> discoverMcpOAuthMetadata(
  String serverUrl, {
  List<String> scopesHint = const [],
  HttpClient Function()? httpClientFactory,
  bool allowLoopbackHttp = false,
}) async {
  final trimmed = serverUrl.trim();
  final serverUri = Uri.tryParse(trimmed);
  if (serverUri == null ||
      !serverUri.hasAuthority ||
      !_isAllowedOAuthEndpoint(serverUri, allowLoopbackHttp: allowLoopbackHttp)) {
    throw const McpOAuthException('无效的远程 MCP 地址（仅支持 HTTPS 或本机回环地址）。');
  }

  final client = (httpClientFactory ?? HttpClient.new)()
    ..connectionTimeout = const Duration(seconds: 15);
  try {
    String? prmUrlFromHeader;
    String wwwScope = '';

    // 1. Probe MCP endpoint to capture RFC 9728 `WWW-Authenticate` challenge.
    try {
      final req = await client
          .postUrl(serverUri)
          .timeout(const Duration(seconds: 15));
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      req.headers.set(
        HttpHeaders.acceptHeader,
        'application/json, text/event-stream',
      );
      req.headers.set(HttpHeaders.userAgentHeader, 'agy-go/1.0');
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': {
            'protocolVersion': '2025-03-26',
            'capabilities': <String, Object?>{},
            'clientInfo': {'name': 'agy-go', 'version': '2.0.0'},
          },
        }),
      );
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final authHeaders = resp.headers['www-authenticate'] ?? const <String>[];
      for (final h in authHeaders) {
        final params = parseWwwAuthenticateParams(h);
        if ((params['resource_metadata'] ?? '').isNotEmpty) {
          prmUrlFromHeader = params['resource_metadata'];
        }
        if ((params['scope'] ?? '').isNotEmpty && wwwScope.isEmpty) {
          wwwScope = params['scope']!.trim();
        }
      }
      await resp.drain<void>();
    } catch (_) {
      // Fall through to well-known discovery paths.
    }

    // 2. Fetch Protected Resource Metadata (RFC 9728).
    final prmCandidates = <String>[];
    if (prmUrlFromHeader != null && prmUrlFromHeader.isNotEmpty) {
      prmCandidates.add(prmUrlFromHeader);
    }
    final cleanPath = serverUri.path.replaceAll(RegExp(r'/+$'), '');
    if (cleanPath.isNotEmpty) {
      prmCandidates.add(
        '${serverUri.origin}/.well-known/oauth-protected-resource$cleanPath',
      );
    }
    prmCandidates.add('${serverUri.origin}/.well-known/oauth-protected-resource');

    String resource = trimmed;
    final authServers = <String>[];
    for (final candidate in prmCandidates.toSet()) {
      final uri = Uri.tryParse(candidate);
      if (uri == null ||
          !_isAllowedOAuthEndpoint(uri, allowLoopbackHttp: allowLoopbackHttp)) {
        continue;
      }
      final body = await _getJsonSafe(client, uri);
      if (body == null) continue;
      final resVal = (body['resource'] as String? ?? '').trim();
      if (resVal.isNotEmpty) resource = resVal;
      final servers = body['authorization_servers'];
      if (servers is List) {
        for (final s in servers) {
          final v = s?.toString().trim() ?? '';
          if (v.isNotEmpty && !authServers.contains(v)) {
            authServers.add(v);
          }
        }
      }
      if (authServers.isNotEmpty) break;
    }

    if (authServers.isEmpty) {
      authServers.add(serverUri.origin);
    }

    // 3. Fetch Authorization Server Metadata (RFC 8414 / OIDC).
    for (final issuerRaw in authServers) {
      final issuerClean = issuerRaw.replaceAll(RegExp(r'/+$'), '');
      final issuerUri = Uri.tryParse(issuerClean);
      if (issuerUri == null ||
          !_isAllowedOAuthEndpoint(
            issuerUri,
            allowLoopbackHttp: allowLoopbackHttp,
          )) {
        continue;
      }
      final issuerPath = issuerUri.path.replaceAll(RegExp(r'/+$'), '');
      final asCandidates = <String>[
        if (issuerPath.isNotEmpty) ...[
          '${issuerUri.origin}/.well-known/oauth-authorization-server$issuerPath',
          '${issuerUri.origin}/.well-known/openid-configuration$issuerPath',
        ],
        '$issuerClean/.well-known/oauth-authorization-server',
        '$issuerClean/.well-known/openid-configuration',
      ];
      for (final candidate in asCandidates.toSet()) {
        final uri = Uri.tryParse(candidate);
        if (uri == null ||
            !_isAllowedOAuthEndpoint(
              uri,
              allowLoopbackHttp: allowLoopbackHttp,
            )) {
          continue;
        }
        final meta = await _getJsonSafe(client, uri);
        if (meta == null) continue;
        final authEndpoint = (meta['authorization_endpoint'] as String? ?? '')
            .trim();
        final tokenEndpoint = (meta['token_endpoint'] as String? ?? '').trim();
        if (authEndpoint.isEmpty || tokenEndpoint.isEmpty) continue;
        final regEndpoint = (meta['registration_endpoint'] as String? ?? '')
            .trim();
        final scope = scopesHint
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .join(' ');
        return McpOAuthMetadata(
          serverUrl: trimmed,
          authorizationEndpoint: authEndpoint,
          tokenEndpoint: tokenEndpoint,
          registrationEndpoint: regEndpoint,
          resource: resource,
          issuer: (meta['issuer'] as String? ?? issuerClean).trim(),
          scope: scope.isNotEmpty ? scope : wwwScope,
        );
      }
    }

    throw const McpOAuthException(
      '该远程 MCP 服务未公开标准 OAuth 2.1 元数据，请展开下方「手动输入 API Token」或前往终端使用 agy 授权。',
    );
  } finally {
    client.close(force: true);
  }
}

/// Registers a public PKCE OAuth client via RFC 7591 Dynamic Client Registration.
Future<({String clientId, String clientSecret})> registerMcpOAuthClient({
  required String registrationEndpoint,
  required String redirectUri,
  HttpClient Function()? httpClientFactory,
  bool allowLoopbackHttp = false,
}) async {
  final uri = Uri.tryParse(registrationEndpoint.trim());
  if (uri == null ||
      !_isAllowedOAuthEndpoint(uri, allowLoopbackHttp: allowLoopbackHttp)) {
    throw const McpOAuthException('无效的 OAuth 客户端注册地址。');
  }
  final client = (httpClientFactory ?? HttpClient.new)()
    ..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.postUrl(uri).timeout(const Duration(seconds: 15));
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    req.headers.set(HttpHeaders.userAgentHeader, 'agy-go/1.0');
    req.write(
      jsonEncode({
        'client_name': 'AGY Go',
        'redirect_uris': [redirectUri],
        'grant_types': ['authorization_code', 'refresh_token'],
        'response_types': ['code'],
        'token_endpoint_auth_method': 'none',
      }),
    );
    final resp = await req.close().timeout(const Duration(seconds: 15));
    final bodyText = await utf8.decoder.bind(resp).join();
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw McpOAuthException(
        'OAuth 动态注册客户端失败（HTTP ${resp.statusCode}）：${_summarizeHttpError(bodyText)}',
      );
    }
    final decoded = jsonDecode(bodyText);
    if (decoded is! Map) {
      throw const McpOAuthException('OAuth 动态注册返回格式无效。');
    }
    final clientId = (decoded['client_id'] as String? ?? '').trim();
    if (clientId.isEmpty) {
      throw const McpOAuthException('OAuth 动态注册响应缺少 client_id。');
    }
    final clientSecret = (decoded['client_secret'] as String? ?? '').trim();
    return (clientId: clientId, clientSecret: clientSecret);
  } on McpOAuthException {
    rethrow;
  } catch (e) {
    throw McpOAuthException('OAuth 动态注册客户端异常：$e');
  } finally {
    client.close(force: true);
  }
}

/// Active loopback OAuth 2.1 PKCE session for a single remote MCP server.
class McpOAuthSession {
  McpOAuthSession._({
    required this.metadata,
    required this.authorizationUri,
    required this.redirectUri,
    required this.expectedState,
    required String clientId,
    required String clientSecret,
    required String codeVerifier,
    required HttpServer server,
    required HttpClient Function()? httpClientFactory,
    required bool allowLoopbackHttp,
  }) : _clientId = clientId,
       _clientSecret = clientSecret,
       _codeVerifier = codeVerifier,
       _server = server,
       _httpClientFactory = httpClientFactory,
       _allowLoopbackHttp = allowLoopbackHttp {
    _listen();
  }

  final McpOAuthMetadata metadata;
  final Uri authorizationUri;
  final String redirectUri;
  final String expectedState;
  final String _clientId;
  final String _clientSecret;
  final String _codeVerifier;
  final HttpServer _server;
  final HttpClient Function()? _httpClientFactory;
  final bool _allowLoopbackHttp;
  final Completer<String> _codeCompleter = Completer<String>();
  bool _closed = false;

  /// Discovers OAuth metadata, binds a loopback callback listener on
  /// `127.0.0.1:<ephemeral>`, performs Dynamic Client Registration when needed,
  /// and returns a ready session with [authorizationUri].
  static Future<McpOAuthSession> start({
    required String serverUrl,
    String clientId = '',
    String clientSecret = '',
    List<String> scopes = const [],
    HttpClient Function()? httpClientFactory,
    bool allowLoopbackHttp = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final redirectUri = 'http://127.0.0.1:${server.port}/callback';
    try {
      final metadata = await discoverMcpOAuthMetadata(
        serverUrl,
        scopesHint: scopes,
        httpClientFactory: httpClientFactory,
        allowLoopbackHttp: allowLoopbackHttp,
      );

      var resolvedClientId = clientId.trim();
      var resolvedClientSecret = clientSecret.trim();
      if (resolvedClientId.isEmpty) {
        if (metadata.registrationEndpoint.isEmpty) {
          throw const McpOAuthException(
            '该服务未开放 OAuth 动态客户端注册且未配置 clientId，请改用手动 API Token 或终端授权。',
          );
        }
        final reg = await registerMcpOAuthClient(
          registrationEndpoint: metadata.registrationEndpoint,
          redirectUri: redirectUri,
          httpClientFactory: httpClientFactory,
          allowLoopbackHttp: allowLoopbackHttp,
        );
        resolvedClientId = reg.clientId;
        resolvedClientSecret = reg.clientSecret;
      }

      final verifier = generatePkceVerifier();
      final challenge = computePkceS256Challenge(verifier);
      final state = generateOAuthState();

      final baseAuthUri = Uri.tryParse(metadata.authorizationEndpoint);
      if (baseAuthUri == null ||
          !_isAllowedOAuthEndpoint(
            baseAuthUri,
            allowLoopbackHttp: allowLoopbackHttp,
          )) {
        throw const McpOAuthException('服务返回的 OAuth 授权地址无效。');
      }

      final params = Map<String, String>.from(baseAuthUri.queryParameters);
      params['response_type'] = 'code';
      params['client_id'] = resolvedClientId;
      params['redirect_uri'] = redirectUri;
      params['code_challenge'] = challenge;
      params['code_challenge_method'] = 'S256';
      params['state'] = state;
      if (metadata.scope.isNotEmpty) {
        params['scope'] = metadata.scope;
      }
      if (metadata.resource.isNotEmpty) {
        params['resource'] = metadata.resource;
      }

      final authUri = baseAuthUri.replace(queryParameters: params);
      return McpOAuthSession._(
        metadata: metadata,
        authorizationUri: authUri,
        redirectUri: redirectUri,
        expectedState: state,
        clientId: resolvedClientId,
        clientSecret: resolvedClientSecret,
        codeVerifier: verifier,
        server: server,
        httpClientFactory: httpClientFactory,
        allowLoopbackHttp: allowLoopbackHttp,
      );
    } catch (_) {
      await server.close(force: true);
      rethrow;
    }
  }

  void _listen() {
    unawaited(
      Future<void>(() async {
        await for (final req in _server) {
          if (req.uri.path == '/favicon.ico') {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            continue;
          }
          final q = req.uri.queryParameters;
          final error = (q['error'] ?? '').trim();
          if (error.isNotEmpty) {
            final desc = (q['error_description'] ?? '').trim();
            final msg = desc.isNotEmpty ? '$error: $desc' : error;
            await _sendCallbackHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '授权未完成',
              body: '服务端返回错误：$msg。请返回 AGY Go 重试。',
            );
            if (!_codeCompleter.isCompleted) {
              _codeCompleter.completeError(McpOAuthException('OAuth 授权失败：$msg'));
            }
            continue;
          }
          final code = (q['code'] ?? '').trim();
          final returnedState = (q['state'] ?? '').trim();
          if (code.isEmpty) {
            await _sendCallbackHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '缺少授权码',
              body: '回调请求中未包含 code 参数，请返回 AGY Go 重试。',
            );
            continue;
          }
          if (returnedState != expectedState) {
            await _sendCallbackHtml(
              req.response,
              statusCode: HttpStatus.badRequest,
              title: '状态校验失败',
              body: 'OAuth state 参数不匹配，已拒绝本次回调。',
            );
            continue;
          }
          await _sendCallbackHtml(
            req.response,
            statusCode: HttpStatus.ok,
            title: '授权成功',
            body: '已收到 OAuth 授权码，请切回 AGY Go 应用完成配置。',
          );
          if (!_codeCompleter.isCompleted) {
            _codeCompleter.complete(code);
          }
        }
      }),
    );
  }

  /// Accepts either a pasted full callback URL (`http://127.0.0.1:.../callback?code=...&state=...`)
  /// or a raw authorization `code` when Android blocks loopback redirects.
  void submitManualCallback(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const McpOAuthException('请粘贴完整的回调链接或授权码。');
    }
    if (_codeCompleter.isCompleted) return;
    if (trimmed.startsWith('http://') ||
        trimmed.startsWith('https://') ||
        trimmed.contains('code=')) {
      final normalized = trimmed.startsWith('http')
          ? trimmed
          : 'http://127.0.0.1/callback?${trimmed.replaceFirst(RegExp(r'^[?&]+'), '')}';
      final uri = Uri.tryParse(normalized);
      if (uri == null) {
        throw const McpOAuthException('无法解析该回调链接，请确认已完整复制。');
      }
      final error = (uri.queryParameters['error'] ?? '').trim();
      if (error.isNotEmpty) {
        final desc = (uri.queryParameters['error_description'] ?? '').trim();
        throw McpOAuthException(
          'OAuth 授权失败：${desc.isNotEmpty ? '$error: $desc' : error}',
        );
      }
      final state = (uri.queryParameters['state'] ?? '').trim();
      if (state.isNotEmpty && state != expectedState) {
        throw const McpOAuthException('回调链接的 state 与当前授权会话不匹配，请重新发起授权。');
      }
      final code = (uri.queryParameters['code'] ?? '').trim();
      if (code.isEmpty) {
        throw const McpOAuthException('回调链接中未找到 code 参数。');
      }
      _codeCompleter.complete(code);
      return;
    }
    _codeCompleter.complete(trimmed);
  }

  /// Waits for the browser callback (or manual paste) and exchanges the
  /// authorization code for an OAuth access/refresh token pair.
  Future<McpOAuthTokenRecord> waitForToken({
    Duration timeout = const Duration(minutes: 5),
  }) async {
    try {
      final code = await _codeCompleter.future.timeout(
        timeout,
        onTimeout: () => throw const McpOAuthException('等待浏览器授权回调超时，请重新点击登录。'),
      );
      return await _exchangeCode(code);
    } finally {
      await _closeServer();
    }
  }

  Future<McpOAuthTokenRecord> _exchangeCode(String code) async {
    final tokenUri = Uri.tryParse(metadata.tokenEndpoint);
    if (tokenUri == null ||
        !_isAllowedOAuthEndpoint(
          tokenUri,
          allowLoopbackHttp: _allowLoopbackHttp,
        )) {
      throw const McpOAuthException('无效的 OAuth Token 交换地址。');
    }

    final form = <String, String>{
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUri,
      'client_id': _clientId,
      'code_verifier': _codeVerifier,
      if (_clientSecret.isNotEmpty) 'client_secret': _clientSecret,
      if (metadata.resource.isNotEmpty) 'resource': metadata.resource,
    };
    return _postTokenForm(
      tokenUri: tokenUri,
      form: form,
      serverUrl: metadata.serverUrl,
      clientId: _clientId,
      clientSecret: _clientSecret,
      resource: metadata.resource,
      httpClientFactory: _httpClientFactory,
    );
  }

  Future<void> cancel() async {
    if (!_codeCompleter.isCompleted) {
      _codeCompleter.completeError(const McpOAuthException('已取消 OAuth 授权。'));
    }
    await _closeServer();
  }

  Future<void> _closeServer() async {
    if (_closed) return;
    _closed = true;
    try {
      await _server.close(force: true);
    } catch (_) {}
  }
}

/// Refreshes a stored [McpOAuthTokenRecord] using its `refresh_token`.
Future<McpOAuthTokenRecord> refreshMcpOAuthToken(
  McpOAuthTokenRecord record, {
  HttpClient Function()? httpClientFactory,
  bool allowLoopbackHttp = false,
}) async {
  if (!record.hasRefreshToken) {
    throw const McpOAuthException('当前凭据未包含 refresh_token，请重新完成 OAuth 登录。');
  }
  var tokenUrl = record.tokenUrl.trim();
  var resource = record.resource.trim();
  if (tokenUrl.isEmpty) {
    final meta = await discoverMcpOAuthMetadata(
      record.serverUrl,
      httpClientFactory: httpClientFactory,
      allowLoopbackHttp: allowLoopbackHttp,
    );
    tokenUrl = meta.tokenEndpoint;
    if (resource.isEmpty) resource = meta.resource;
  }
  final tokenUri = Uri.tryParse(tokenUrl);
  if (tokenUri == null ||
      !_isAllowedOAuthEndpoint(tokenUri, allowLoopbackHttp: allowLoopbackHttp)) {
    throw const McpOAuthException('无效的 OAuth 刷新地址。');
  }
  final form = <String, String>{
    'grant_type': 'refresh_token',
    'refresh_token': record.refreshToken,
    if (record.clientId.isNotEmpty) 'client_id': record.clientId,
    if (record.clientSecret.isNotEmpty) 'client_secret': record.clientSecret,
    if (resource.isNotEmpty) 'resource': resource,
  };
  final refreshed = await _postTokenForm(
    tokenUri: tokenUri,
    form: form,
    serverUrl: record.serverUrl,
    clientId: record.clientId,
    clientSecret: record.clientSecret,
    resource: resource,
    fallbackRefreshToken: record.refreshToken,
    fallbackScope: record.scope,
    httpClientFactory: httpClientFactory,
  );
  return refreshed;
}

/// Reads all stored MCP OAuth token records from
/// `<homePath>/.gemini/antigravity-cli/mcp_oauth_tokens.json`.
Future<Map<String, McpOAuthTokenRecord>> readMcpOAuthTokens(
  String homePath,
) async {
  final path = mcpOAuthTokensPathForHome(homePath);
  if (path.isEmpty) return const {};
  final json = await _readJsonObject(path);
  final out = <String, McpOAuthTokenRecord>{};
  for (final kv in json.entries) {
    if (kv.value is! Map) continue;
    final record = McpOAuthTokenRecord.fromAgyJson(
      kv.key,
      kv.value as Map<Object?, Object?>,
    );
    if (record.hasAccessToken) {
      out[kv.key] = record;
    }
  }
  return out;
}

/// Persists [record] into `<homePath>/.gemini/antigravity-cli/mcp_oauth_tokens.json`.
Future<void> saveMcpOAuthToken({
  required String homePath,
  required McpOAuthTokenRecord record,
}) async {
  final path = mcpOAuthTokensPathForHome(homePath);
  if (path.isEmpty) return;
  final current = await _readJsonObject(path);
  current[record.serverUrl] = record.toAgyJson();
  await _writeJsonObjectAtomic(path, current);
}

/// Removes [serverUrl] from `<homePath>/.gemini/antigravity-cli/mcp_oauth_tokens.json`.
Future<void> removeMcpOAuthToken({
  required String homePath,
  required String serverUrl,
}) async {
  final path = mcpOAuthTokensPathForHome(homePath);
  if (path.isEmpty) return;
  final current = await _readJsonObject(path);
  if (current.remove(serverUrl) != null) {
    await _writeJsonObjectAtomic(path, current);
  }
}

/// Writes an authorized remote MCP server entry into `~/.gemini/config/mcp_config.json`
/// so both `agy` CLI and `agy acp` sessions mount it immediately.
Future<void> persistPluginMcpAuthOverride({
  required String globalMcpConfigPath,
  required String pluginId,
  required String serverKey,
  required String serverUrl,
  required String authorizationHeader,
  String transportType = 'http',
}) async {
  if (globalMcpConfigPath.trim().isEmpty || serverUrl.trim().isEmpty) return;
  final globalMcp = await _readJsonObject(globalMcpConfigPath);
  final mcpServers = globalMcp['mcpServers'] is Map
      ? Map<String, Object?>.from(globalMcp['mcpServers'] as Map)
      : <String, Object?>{};

  final key = pluginMcpOverrideKey(pluginId, serverKey);
  final existing = mcpServers[key] is Map
      ? Map<String, Object?>.from(mcpServers[key] as Map)
      : <String, Object?>{};
  final headers = existing['headers'] is Map
      ? Map<String, Object?>.from(existing['headers'] as Map)
      : <String, Object?>{};
  headers['Authorization'] = authorizationHeader.trim();

  existing['serverUrl'] = serverUrl.trim();
  existing['headers'] = headers;
  if (transportType == 'sse') {
    existing['type'] = 'sse';
  }
  existing.remove('disabled');
  mcpServers[key] = existing;
  globalMcp['mcpServers'] = mcpServers;
  await _writeJsonObjectAtomic(globalMcpConfigPath, globalMcp);
}

/// Removes the plugin MCP override entry from `~/.gemini/config/mcp_config.json`.
Future<void> removePluginMcpAuthOverride({
  required String globalMcpConfigPath,
  required String pluginId,
  required String serverKey,
  String serverUrl = '',
}) async {
  if (globalMcpConfigPath.trim().isEmpty) return;
  final globalMcp = await _readJsonObject(globalMcpConfigPath);
  final rawServers = globalMcp['mcpServers'];
  if (rawServers is! Map) return;
  final mcpServers = Map<String, Object?>.from(rawServers);
  var changed = false;

  final keysToRemove = <String>{
    pluginMcpOverrideKey(pluginId, serverKey),
    '${pluginId}_$serverKey',
  };
  for (final k in keysToRemove) {
    if (mcpServers.remove(k) != null) changed = true;
  }
  if (serverUrl.trim().isNotEmpty) {
    final normalized = _normalizeServerUrl(serverUrl);
    final urlMatches = <String>[];
    for (final kv in mcpServers.entries) {
      if (kv.value is! Map) continue;
      final m = kv.value as Map;
      final u = (m['serverUrl'] as String? ??
              m['url'] as String? ??
              m['httpUrl'] as String? ??
              '')
          .trim();
      if (_normalizeServerUrl(u) == normalized) {
        urlMatches.add(kv.key);
      }
    }
    for (final k in urlMatches) {
      if (mcpServers.remove(k) != null) changed = true;
    }
  }
  if (changed) {
    globalMcp['mcpServers'] = mcpServers;
    await _writeJsonObjectAtomic(globalMcpConfigPath, globalMcp);
  }
}

/// Checks whether [globalMcpJson] already carries an enabled entry with an
/// `Authorization` header for the given plugin MCP server.
bool hasAuthorizedPluginMcpInConfig({
  required Map<String, Object?> globalMcpJson,
  required String pluginId,
  required String serverKey,
  required String serverUrl,
}) {
  final servers = globalMcpJson['mcpServers'];
  if (servers is! Map) return false;
  final normalizedUrl = _normalizeServerUrl(serverUrl);
  final candidateKeys = <String>{
    pluginMcpOverrideKey(pluginId, serverKey),
    '${pluginId}_$serverKey',
    serverKey,
  };
  for (final kv in servers.entries) {
    if (kv.value is! Map) continue;
    final m = kv.value as Map;
    if (m['disabled'] == true) continue;
    final keyMatches = candidateKeys.contains(kv.key.toString());
    final entryUrl = (m['serverUrl'] as String? ??
            m['url'] as String? ??
            m['httpUrl'] as String? ??
            '')
        .trim();
    final urlMatches =
        normalizedUrl.isNotEmpty &&
        _normalizeServerUrl(entryUrl) == normalizedUrl;
    if (!keyMatches && !urlMatches) continue;
    final headers = m['headers'];
    if (headers is Map) {
      for (final hk in headers.keys) {
        if (hk.toString().toLowerCase() == 'authorization' &&
            (headers[hk]?.toString().trim().isNotEmpty ?? false)) {
          return true;
        }
      }
    }
  }
  return false;
}

/// Silently refreshes any stored MCP OAuth tokens that expire within 5 minutes
/// and updates matching entries in `~/.gemini/config/mcp_config.json`.
///
/// Returns the number of tokens successfully refreshed.
Future<int> refreshExpiredMcpOAuthTokens({
  required String homePath,
  required String globalMcpConfigPath,
  HttpClient Function()? httpClientFactory,
  bool allowLoopbackHttp = false,
}) async {
  final tokens = await readMcpOAuthTokens(homePath);
  if (tokens.isEmpty) return 0;

  var refreshedCount = 0;
  final updatedTokens = <String, McpOAuthTokenRecord>{};
  for (final kv in tokens.entries) {
    final rec = kv.value;
    if (!rec.needsRefresh || !rec.hasRefreshToken) continue;
    try {
      final fresh = await refreshMcpOAuthToken(
        rec,
        httpClientFactory: httpClientFactory,
        allowLoopbackHttp: allowLoopbackHttp,
      );
      await saveMcpOAuthToken(homePath: homePath, record: fresh);
      updatedTokens[_normalizeServerUrl(fresh.serverUrl)] = fresh;
      refreshedCount++;
    } catch (_) {
      // Non-fatal: keep existing token so session startup is never blocked.
    }
  }

  if (updatedTokens.isEmpty || globalMcpConfigPath.trim().isEmpty) {
    return refreshedCount;
  }

  final globalMcp = await _readJsonObject(globalMcpConfigPath);
  final rawServers = globalMcp['mcpServers'];
  if (rawServers is Map) {
    final mcpServers = Map<String, Object?>.from(rawServers);
    var changed = false;
    for (final kv in mcpServers.entries) {
      if (kv.value is! Map) continue;
      final m = Map<String, Object?>.from(kv.value as Map);
      final u = (m['serverUrl'] as String? ??
              m['url'] as String? ??
              m['httpUrl'] as String? ??
              '')
          .trim();
      final fresh = updatedTokens[_normalizeServerUrl(u)];
      if (fresh == null) continue;
      final headers = m['headers'] is Map
          ? Map<String, Object?>.from(m['headers'] as Map)
          : <String, Object?>{};
      headers['Authorization'] = fresh.authorizationHeader;
      m['headers'] = headers;
      mcpServers[kv.key] = m;
      changed = true;
    }
    if (changed) {
      globalMcp['mcpServers'] = mcpServers;
      await _writeJsonObjectAtomic(globalMcpConfigPath, globalMcp);
    }
  }

  return refreshedCount;
}

String _normalizeServerUrl(String raw) =>
    raw.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase();

Future<McpOAuthTokenRecord> _postTokenForm({
  required Uri tokenUri,
  required Map<String, String> form,
  required String serverUrl,
  required String clientId,
  required String clientSecret,
  required String resource,
  String fallbackRefreshToken = '',
  String fallbackScope = '',
  HttpClient Function()? httpClientFactory,
}) async {
  final client = (httpClientFactory ?? HttpClient.new)()
    ..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client
        .postUrl(tokenUri)
        .timeout(const Duration(seconds: 20));
    req.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/x-www-form-urlencoded',
    );
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    req.headers.set(HttpHeaders.userAgentHeader, 'agy-go/1.0');
    final encodedBody = form.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    req.write(encodedBody);
    final resp = await req.close().timeout(const Duration(seconds: 20));
    final bodyText = await utf8.decoder.bind(resp).join();
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw McpOAuthException(
        '换取 OAuth Token 失败（HTTP ${resp.statusCode}）：${_summarizeHttpError(bodyText)}',
      );
    }
    final decoded = jsonDecode(bodyText);
    if (decoded is! Map) {
      throw const McpOAuthException('OAuth Token 响应格式无效。');
    }
    final accessToken = (decoded['access_token'] as String? ?? '').trim();
    if (accessToken.isEmpty) {
      throw const McpOAuthException('OAuth Token 响应缺少 access_token。');
    }
    final refreshToken = (decoded['refresh_token'] as String? ?? '').trim();
    final tokenType = (decoded['token_type'] as String? ?? 'Bearer').trim();
    final scope = (decoded['scope'] as String? ?? '').trim();
    final expiresIn = (decoded['expires_in'] as num?)?.toInt();
    final expiry = expiresIn != null && expiresIn > 0
        ? DateTime.now().toUtc().add(Duration(seconds: expiresIn))
        : null;
    return McpOAuthTokenRecord(
      serverUrl: serverUrl,
      accessToken: accessToken,
      refreshToken: refreshToken.isNotEmpty
          ? refreshToken
          : fallbackRefreshToken,
      tokenType: tokenType.isEmpty ? 'Bearer' : tokenType,
      expiry: expiry,
      scope: scope.isNotEmpty ? scope : fallbackScope,
      clientId: clientId,
      clientSecret: clientSecret,
      tokenUrl: tokenUri.toString(),
      resource: resource,
    );
  } on McpOAuthException {
    rethrow;
  } catch (e) {
    throw McpOAuthException('OAuth Token 请求失败：$e');
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, Object?>?> _getJsonSafe(HttpClient client, Uri uri) async {
  try {
    final req = await client.getUrl(uri).timeout(const Duration(seconds: 12));
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    req.headers.set(HttpHeaders.userAgentHeader, 'agy-go/1.0');
    final resp = await req.close().timeout(const Duration(seconds: 12));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      await resp.drain<void>();
      return null;
    }
    final text = await utf8.decoder.bind(resp).join();
    final decoded = jsonDecode(text);
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    }
  } catch (_) {}
  return null;
}

Future<void> _sendCallbackHtml(
  HttpResponse response, {
  required int statusCode,
  required String title,
  required String body,
}) async {
  String esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
  response.statusCode = statusCode;
  response.headers.contentType = ContentType.html;
  response.write('''<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${esc(title)} · AGY Go</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
    background: #101418; color: #e8edf2; display: flex; align-items: center;
    justify-content: center; min-height: 100vh; margin: 0; padding: 24px; }
  .card { max-width: 420px; background: #1a2129; border: 1px solid #2b3643;
    border-radius: 16px; padding: 24px; text-align: center; }
  h1 { font-size: 20px; margin: 0 0 12px; }
  p { font-size: 14px; line-height: 1.6; color: #b5c1ce; margin: 0; }
</style>
</head>
<body>
  <div class="card">
    <h1>${esc(title)}</h1>
    <p>${esc(body)}</p>
  </div>
</body>
</html>''');
  await response.close();
}

String _summarizeHttpError(String body) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) return '空响应';
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) {
      final err = (decoded['error_description'] ??
              decoded['message'] ??
              decoded['error'] ??
              '')
          .toString()
          .trim();
      if (err.isNotEmpty) return err;
    }
  } catch (_) {}
  return trimmed.length > 180 ? '${trimmed.substring(0, 180)}…' : trimmed;
}

Future<Map<String, Object?>> _readJsonObject(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) return <String, Object?>{};
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    }
  } catch (_) {}
  return <String, Object?>{};
}

Future<void> _writeJsonObjectAtomic(
  String path,
  Map<String, Object?> map,
) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final encoder = const JsonEncoder.withIndent('  ');
  final tmp = File('$path.tmp.${DateTime.now().microsecondsSinceEpoch}');
  await tmp.writeAsString('${encoder.convert(map)}\n');
  await tmp.rename(path);
}
