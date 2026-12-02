/// [JA] URL・Gist ID・GitHub ユーザー名のセキュリティ検証ユーティリティ
/// [EN] Security validation utilities for URLs, Gist IDs, and GitHub usernames
class UrlSecurity {
  UrlSecurity._();

  static final RegExp _gistIdPattern = RegExp(r'^[a-zA-Z0-9_-]+$');
  static final RegExp _githubUsernamePattern = RegExp(r'^[a-zA-Z0-9-]+$');

  /// [JA] 外部ブラウザ起動を許可する安全な HTTP/HTTPS URL か判定する
  /// [EN] Returns true only for http/https URIs with a non-empty host
  static bool isSafeHttpUrl(Uri? uri) {
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    return (scheme == 'https' || scheme == 'http') && uri.host.isNotEmpty;
  }

  /// [JA] Gist の raw コンテンツ取得先として信頼できる HTTPS URL か判定する
  /// [EN] Returns true only for HTTPS URLs hosted on gist.githubusercontent.com
  static bool isTrustedGistRawUrl(Uri? uri) {
    if (uri == null) return false;
    return uri.scheme.toLowerCase() == 'https' &&
        uri.host.toLowerCase() == 'gist.githubusercontent.com';
  }

  /// [JA] API パスに安全に埋め込める Gist ID 形式か判定する（パストラバーサル等を防止）
  /// [EN] Validates that a Gist ID contains only safe path-segment characters
  static bool isValidGistId(String gistId) {
    final trimmed = gistId.trim();
    return trimmed.isNotEmpty && _gistIdPattern.hasMatch(trimmed);
  }

  /// [JA] GitHub ユーザー名として安全な文字種のみか判定する
  /// [EN] Validates that a GitHub username contains only safe path-segment characters
  static bool isValidGithubUsername(String username) {
    final trimmed = username.trim();
    return trimmed.isNotEmpty && _githubUsernamePattern.hasMatch(trimmed);
  }
}
