/// Verified Douyin account info returned by `/webcast/user/me/`.
class DouyinAccountInfo {
  const DouyinAccountInfo({required this.nickname, this.uid = '', this.displayId = ''});

  final String nickname;
  final String uid;
  final String displayId;
}

const List<String> _douyinSessionCookieNames = <String>['sessionid', 'sessionid_ss'];

/// Builds the cookie header to store after a web login, or null while the
/// browser session has not signed in yet.
///
/// Visiting Douyin anonymously already sets plenty of cookies (`ttwid`,
/// `msToken`, ...), so only a session cookie proves the scan went through.
String? douyinLoginCookie(Map<String, String> cookies) {
  if (!_douyinSessionCookieNames.any((name) => (cookies[name] ?? '').isNotEmpty)) return null;

  return [
    for (final MapEntry<String, String> cookie in cookies.entries)
      if (cookie.key.isNotEmpty && cookie.value.isNotEmpty) '${cookie.key}=${cookie.value}',
  ].join('; ');
}

/// Merges cookie maps across Douyin subdomains (e.g. `www.douyin.com` and
/// `live.douyin.com`), letting later maps override earlier ones on key
/// collisions, and returns the serialized cookie header when a session cookie
/// is present.
String? mergeDouyinLoginCookies(Iterable<Map<String, String>> cookieSets) {
  final merged = <String, String>{};
  for (final map in cookieSets) {
    for (final entry in map.entries) {
      final key = entry.key.trim();
      final value = entry.value.trim();
      if (key.isEmpty || value.isEmpty) continue;
      merged[key] = value;
    }
  }
  return douyinLoginCookie(merged);
}

/// Parses a `Cookie` header string into a key/value map.
Map<String, String> parseDouyinCookieHeader(String header) {
  final result = <String, String>{};
  for (final rawPart in header.split(';')) {
    final part = rawPart.trim();
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    final key = part.substring(0, eq).trim();
    final value = part.substring(eq + 1).trim();
    if (key.isNotEmpty && value.isNotEmpty) {
      result[key] = value;
    }
  }
  return result;
}

/// Whether [cookieHeader] carries an authenticated Douyin session token
/// (`sessionid` or `sessionid_ss`), as opposed to anonymous `ttwid`-only cookies.
bool hasDouyinSessionCookie(String cookieHeader) {
  if (cookieHeader.trim().isEmpty) return false;
  final parsed = parseDouyinCookieHeader(cookieHeader);
  return _douyinSessionCookieNames.any((name) => (parsed[name] ?? '').isNotEmpty);
}

/// Extracts verified account metadata from `https://live.douyin.com/webcast/user/me/`.
///
/// Unauthenticated requests still return a non-empty `data` map containing
/// `message: "User doesn't login"` alongside `status_code: 20003`, so both
/// `status_code == 0` and a real user identity field are required.
DouyinAccountInfo? parseDouyinUserInfo(Map<String, dynamic> response) {
  final statusCode = response['status_code'];
  if (statusCode != 0 && statusCode != '0') return null;

  final data = response['data'];
  if (data is! Map) return null;

  final nickname = '${data['nickname'] ?? ''}'.trim();
  final uid = '${data['id_str'] ?? data['id'] ?? ''}'.trim();
  final displayId = '${data['display_id'] ?? ''}'.trim();
  if (nickname.isEmpty && (uid.isEmpty || uid == '0')) return null;

  return DouyinAccountInfo(
    nickname: nickname.isNotEmpty ? nickname : (displayId.isNotEmpty ? displayId : uid),
    uid: uid,
    displayId: displayId,
  );
}
