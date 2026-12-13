import 'package:flutter/services.dart';

/// Passwords kept on this device and typed into the remote as keystrokes.
/// Storage, encryption and the Face ID / Touch ID check live in
/// `flutter/apple/CredentialVault.swift`.
class VaultEntry {
  final String id;
  final String name;
  final String username;

  /// IDs of the remote devices this password belongs to.
  final List<String> peers;
  final bool allPeers;

  /// Press Enter after typing the password.
  final bool enter;

  const VaultEntry({
    this.id = '',
    required this.name,
    this.username = '',
    this.peers = const [],
    this.allPeers = false,
    this.enter = false,
  });

  bool isLinkedTo(String peerId) => allPeers || peers.contains(peerId);

  factory VaultEntry.fromMap(Map map) => VaultEntry(
        id: map['id'],
        name: map['name'],
        username: map['username'],
        peers: List<String>.from(map['peers']),
        allPeers: map['allPeers'],
        enter: map['enter'],
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'username': username,
        'peers': peers,
        'allPeers': allPeers,
        'enter': enter,
      };
}

/// Codes from the native side, plus the ones [sendVaultEntry] adds.
class VaultException implements Exception {
  static const cancelled = 'cancelled';
  static const lockedOut = 'lockedOut';
  static const unavailable = 'unavailable';
  static const invalidated = 'invalidated';
  static const authFailed = 'authFailed';
  static const corrupt = 'corrupt';
  static const failed = 'failed';
  static const sessionLost = 'sessionLost';
  static const noInput = 'noInput';
  static const insecure = 'insecure';
  static const unlinked = 'unlinked';
  static const remoteClipboard = 'remoteClipboard';

  final String code;
  const VaultException(this.code);

  @override
  String toString() => 'VaultException($code)';
}

class VaultContents {
  final List<VaultEntry> entries;

  /// 'biometry', 'passcode', or null while the vault is empty.
  final String? protection;

  /// [VaultException.unavailable] or [VaultException.invalidated], if any.
  final String? problem;

  const VaultContents(this.entries, {this.protection, this.problem});
}

class CredentialVault {
  const CredentialVault();

  static const _channel =
      MethodChannel('org.rustdesk.rustdesk/credential_vault');

  Future<T?> _invoke<T>(String method, [Map<String, dynamic>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw VaultException(e.code);
    } on MissingPluginException {
      throw const VaultException(VaultException.unavailable);
    }
  }

  Future<VaultContents> load() async {
    final map = await _invoke<Map>('load');
    if (map == null) throw const VaultException(VaultException.failed);
    return VaultContents(
      [for (final e in map['entries'] as List) VaultEntry.fromMap(e as Map)],
      protection: map['protection'],
      problem: map['problem'],
    );
  }

  /// Asks for Face ID, Touch ID or the login password on every call.
  /// The returned entry is verified; the one from [load] is only for display.
  Future<(VaultEntry, String)> unlock(String id, String reason) async {
    final map = await _invoke<Map>('unlock', {'id': id, 'reason': reason});
    if (map == null) throw const VaultException(VaultException.failed);
    return (VaultEntry.fromMap(map['entry'] as Map), map['password'] as String);
  }

  /// An entry without an id is added. A null [password] keeps the stored one,
  /// which needs an unlock.
  Future<void> save(VaultEntry entry, String? password, String reason) =>
      _invoke(
          'save', {...entry.toMap(), 'password': password, 'reason': reason});

  Future<void> delete(String id) => _invoke('delete', {'id': id});

  Future<void> reset() => _invoke('reset');
}

/// Entries for [peerId] first, the rest second.
(List<VaultEntry>, List<VaultEntry>) splitVaultEntries(
    List<VaultEntry> entries, String peerId) {
  return (
    entries.where((e) => e.isLinkedTo(peerId)).toList(),
    entries.where((e) => !e.isLinkedTo(peerId)).toList(),
  );
}

/// Whether [peerId] is an IP address, with or without a port, on the local
/// network. Host names are not: nothing here knows what they resolved to.
bool isLanAddress(String peerId) {
  var host = peerId;
  final bracketed = RegExp(r'^\[(.+)\](:\d{1,5})?$').firstMatch(peerId);
  if (bracketed != null) {
    host = bracketed[1]!;
  } else if (peerId.contains('.') && !peerId.contains('::')) {
    host = peerId.replaceFirst(RegExp(r':\d{1,5}$'), '');
  }
  // The system resolver reads 010.0.0.1 as octal, which is 8.0.0.1.
  if (RegExp(r'(^|[.:])0\d+\.|\.0\d').hasMatch(host)) return false;
  List<int> b;
  try {
    if (host.contains(':')) {
      b = Uri.parseIPv6Address(host.replaceFirst(RegExp(r'%[\w.-]+$'), ''));
      final mapped =
          b.take(10).every((v) => v == 0) && b[10] == 0xff && b[11] == 0xff;
      if (!mapped) {
        return b.take(15).every((v) => v == 0) && b[15] == 1 || // ::1
            b[0] & 0xfe == 0xfc || // fc00::/7
            b[0] == 0xfe && b[1] & 0xc0 == 0x80; // fe80::/10
      }
      b = b.sublist(12);
    } else {
      b = Uri.parseIPv4Address(host);
    }
  } on FormatException {
    return false;
  }
  return b[0] == 10 ||
      b[0] == 127 ||
      b[0] == 172 && b[1] & 0xf0 == 16 ||
      b[0] == 192 && b[1] == 168 ||
      b[0] == 169 && b[1] == 254;
}

/// Why a password must not be typed into the session right now, or null.
String? vaultSendBlock({
  required bool connected,
  required bool viewOnly,
  required bool keyboard,
  required bool? secure,
  required bool lan,
}) {
  // `secure` is null while (re)connecting.
  if (!connected || secure == null) return VaultException.sessionLost;
  if (viewOnly || !keyboard) return VaultException.noInput;
  // Connecting by IP address is never encrypted. That is accepted on the LAN.
  if (!secure && !lan) return VaultException.insecure;
  return null;
}

/// The session a password is typed into.
abstract class VaultTarget {
  String get peerId;

  /// Linux peers on Wayland paste non-ASCII text through the remote clipboard
  /// and leave it there.
  bool get isWayland;

  /// See [vaultSendBlock]. Also reports [VaultException.sessionLost] when the
  /// session was interrupted since this target was made, even if it is back.
  String? get block;

  Future<void> type(String text);
  Future<void> pressEnter();
}

/// The remote handles a typed string and a key press separately. Without a gap
/// Enter can take effect before the last characters.
const kVaultEnterDelay = Duration(milliseconds: 150);

/// Unlocks [entryId] and types it into [target]. Nothing is typed unless the
/// session passes the checks both before and after the unlock.
Future<void> sendVaultEntry({
  required CredentialVault vault,
  required VaultTarget target,
  required String entryId,
  required String reason,
  bool allowUnlinked = false,
}) async {
  void check() {
    final block = target.block;
    if (block != null) throw VaultException(block);
  }

  check();
  final (entry, password) = await vault.unlock(entryId, reason);
  check();
  if (!allowUnlinked && !entry.isLinkedTo(target.peerId)) {
    throw const VaultException(VaultException.unlinked);
  }
  if (target.isWayland && password.codeUnits.any((c) => c > 0x7f)) {
    throw const VaultException(VaultException.remoteClipboard);
  }
  await target.type(password);
  if (entry.enter) {
    await Future.delayed(kVaultEnterDelay);
    check();
    await target.pressEnter();
  }
}
