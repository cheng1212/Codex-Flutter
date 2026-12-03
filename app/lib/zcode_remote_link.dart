/// ZCode's account-based remote page is independent of our server engines.
const zcodeRemoteHost = 'zcode.z.ai';
const _remotePath = '/remote/v4';

/// Keep the provider's opaque query intact; never synthesize an auth proof.
Uri? parseZCodeRemoteLink(String text) {
  final raw = text.trim();
  if (raw.isEmpty ||
      raw.length > 4096 ||
      raw.contains(RegExp(r'[\x00-\x1f\x7f\\]'))) {
    return null;
  }
  try {
    final uri = Uri.parse(raw);
    final authority = uri.authority.toLowerCase();
    if (uri.scheme != 'https' ||
        (authority != zcodeRemoteHost && authority != '$zcodeRemoteHost:443') ||
        uri.path != _remotePath ||
        uri.hasFragment) {
      return null;
    }
    final params = uri.queryParametersAll;
    for (final key in ['sid', 'mid']) {
      final values = params[key];
      if (values == null ||
          values.length != 1 ||
          values.single.trim().isEmpty ||
          values.single.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
        return null;
      }
    }
    return uri;
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}
