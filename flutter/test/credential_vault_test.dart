import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common/widgets/credential_vault.dart';
import 'package:flutter_hbb/models/credential_vault.dart';

const _mac = VaultEntry(id: 'a', name: 'Mac login', peers: ['123']);
const _win =
    VaultEntry(id: 'b', name: 'Windows admin', peers: ['456'], enter: true);

class _FakeVault extends CredentialVault {
  List<VaultEntry> entries;
  String password = 'fake pw ';
  String? problem;
  VaultException? refusal;
  int prompts = 0;
  void Function()? duringPrompt;
  (VaultEntry, String?)? saved;

  _FakeVault(this.entries);

  @override
  Future<VaultContents> load() async =>
      VaultContents(entries, protection: 'biometry', problem: problem);

  @override
  Future<(VaultEntry, String)> unlock(String id, String reason) async {
    prompts++;
    duringPrompt?.call();
    if (refusal != null) throw refusal!;
    return (entries.firstWhere((e) => e.id == id), password);
  }

  @override
  Future<void> save(VaultEntry entry, String? password, String reason) async {
    saved = (entry, password);
  }
}

class _FakeTarget implements VaultTarget {
  final sent = <String>[];
  @override
  String peerId = '123';
  @override
  bool isWayland = false;
  String? Function()? blockOf;
  String? _block;
  set block(String? value) => _block = value;
  @override
  String? get block => blockOf != null ? blockOf!() : _block;

  @override
  Future<void> type(String text) async => sent.add(text);
  @override
  Future<void> pressEnter() async => sent.add('<enter>');
}

void main() {
  group('sendVaultEntry', () {
    late _FakeVault vault;
    late _FakeTarget target;
    setUp(() {
      vault = _FakeVault([_mac, _win]);
      target = _FakeTarget();
    });

    Future<String?> send(String id, {bool allowUnlinked = false}) async {
      try {
        await sendVaultEntry(
            vault: vault,
            target: target,
            entryId: id,
            reason: '',
            allowUnlinked: allowUnlinked);
        return null;
      } on VaultException catch (e) {
        return e.code;
      }
    }

    test('types the exact password, prompts every time, no Enter by default',
        () async {
      expect(await send('a'), isNull);
      expect(await send('a'), isNull);
      expect(target.sent, ['fake pw ', 'fake pw ']);
      expect(vault.prompts, 2);
    });

    test('a blocked session is refused before the prompt', () async {
      target.block = VaultException.insecure;
      expect(await send('a'), VaultException.insecure);
      expect(vault.prompts, 0);
      expect(target.sent, isEmpty);
    });

    test('a session lost during the prompt gets nothing', () async {
      vault.duringPrompt = () => target.block = VaultException.sessionLost;
      expect(await send('a'), VaultException.sessionLost);
      expect(target.sent, isEmpty);
    });

    test('a reconnect is judged by the new connection', () async {
      bool? secure = false;
      var lan = true;
      target.blockOf = () => vaultSendBlock(
          connected: true,
          viewOnly: false,
          keyboard: true,
          secure: secure,
          lan: lan);
      expect(await send('a'), isNull);
      vault.duringPrompt = () => secure = null;
      expect(await send('a'), VaultException.sessionLost);
      vault.duringPrompt = null;
      secure = false;
      lan = false;
      expect(await send('a'), VaultException.insecure);
      expect(target.sent, ['fake pw ']);
    });

    test('a refused unlock sends nothing', () async {
      vault.refusal = const VaultException(VaultException.cancelled);
      expect(await send('a'), VaultException.cancelled);
      expect(target.sent, isEmpty);
    });

    test('another device needs explicit consent', () async {
      expect(await send('b'), VaultException.unlinked);
      expect(target.sent, isEmpty);
      expect(await send('b', allowUnlinked: true), isNull);
      expect(target.sent, ['fake pw ', '<enter>']);
    });

    test('Wayland refuses text that would go through the clipboard', () async {
      target.isWayland = true;
      vault.password = 'fäke';
      expect(await send('a'), VaultException.remoteClipboard);
      expect(target.sent, isEmpty);
      vault.password = 'fake';
      expect(await send('a'), isNull);
    });
  });

  test('a session must be connected, controllable and encrypted', () {
    String? block(
            {bool connected = true,
            bool viewOnly = false,
            bool keyboard = true,
            bool? secure = true,
            bool lan = false}) =>
        vaultSendBlock(
            connected: connected,
            viewOnly: viewOnly,
            keyboard: keyboard,
            secure: secure,
            lan: lan);
    expect(block(), isNull);
    expect(block(connected: false), VaultException.sessionLost);
    expect(block(viewOnly: true), VaultException.noInput);
    expect(block(keyboard: false), VaultException.noInput);
    expect(block(secure: false), VaultException.insecure);
    expect(block(secure: null), VaultException.sessionLost);

    expect(block(secure: false, lan: true), isNull);
    expect(block(secure: null, lan: true), VaultException.sessionLost);
    expect(block(secure: false, lan: true, connected: false),
        VaultException.sessionLost);
    expect(block(secure: false, lan: true, viewOnly: true),
        VaultException.noInput);
    expect(block(secure: false, lan: true, keyboard: false),
        VaultException.noInput);
  });

  test('only local network IP addresses count as LAN', () {
    for (final ip in [
      '10.0.0.0',
      '10.255.255.255',
      '172.16.0.0',
      '172.31.255.255',
      '192.168.0.0',
      '192.168.255.255',
      '169.254.0.1',
      '127.0.0.1',
      '192.168.93.138:21118',
      '::1',
      '[::1]:21118',
      'fe80::1',
      'febf::1',
      'fe80::1%en0',
      '[fe80::1%en0]:21118',
      'fc00::1',
      'FDFF::1',
      '[fd00::1]',
      '::ffff:192.168.1.2',
      '[::ffff:10.0.0.1]:21118',
      '::ffff:c0a8:102',
    ]) {
      expect(isLanAddress(ip), isTrue, reason: ip);
    }
    for (final other in [
      '9.255.255.255',
      '11.0.0.0',
      '172.15.255.255',
      '172.32.0.0',
      '192.167.255.255',
      '192.169.0.0',
      '169.253.255.255',
      '169.255.0.0',
      '126.255.255.255',
      '128.0.0.0',
      '100.64.0.1',
      '8.8.8.8:21118',
      '0.0.0.0',
      '010.0.0.1',
      '10.0.0.010',
      '::ffff:010.0.0.1',
      '::',
      '::2',
      'fe7f::1',
      'fec0::1',
      'fbff::1',
      'fe00::1',
      '2001:db8::1',
      '[2001:db8::1]:21118',
      '::ffff:8.8.8.8',
      '::10.0.0.1',
      '64:ff9b::10.0.0.1',
      '114787302',
      '10',
      '10.1',
      '192.168.1.2@example.com',
      '192.168.1.2/r',
      '192.168.1.2.example.com:21118',
      'nas.local:21118',
      'localhost',
      '',
    ]) {
      expect(isLanAddress(other), isFalse, reason: other);
    }
  });

  test('native error codes reach the caller', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('org.rustdesk.rustdesk/credential_vault');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel, (call) async => throw PlatformException(code: 'lockedOut'));
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await expectLater(
        const CredentialVault().unlock('a', ''),
        throwsA(isA<VaultException>()
            .having((e) => e.code, 'code', VaultException.lockedOut)));
  });

  Future<void> pump(WidgetTester tester, _FakeVault vault,
      {void Function(VaultPick)? onPick}) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CredentialVaultView(
            vault: vault,
            peerId: '123',
            peerLabel: 'Studio (123)',
            onPick: onPick ?? (_) {},
            tr: (s) => s,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('shows this device first and confirms before using another',
      (tester) async {
    final picks = <VaultPick>[];
    await pump(tester, _FakeVault([_win, _mac]), onPick: picks.add);
    expect(find.text('Mac login'), findsOneWidget);
    expect(find.text('Windows admin'), findsNothing);
    await tester.tap(find.text('Mac login'));
    expect(picks.single.allowUnlinked, isFalse);

    await tester.tap(find.text('Other'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Windows admin'));
    await tester.pumpAndSettle();
    expect(picks, hasLength(1));
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(picks.last.entry.id, 'b');
    expect(picks.last.allowUnlinked, isTrue);
  });

  testWidgets('a new entry is linked to this device with Enter off',
      (tester) async {
    final vault = _FakeVault([]);
    await pump(tester, vault);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'New');
    await tester.enterText(
        find.widgetWithText(TextField, 'Password'), ' fake ');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    final (entry, password) = vault.saved!;
    expect(entry.peers, ['123']);
    expect(entry.allPeers, isFalse);
    expect(entry.enter, isFalse);
    expect(password, ' fake ');
  });

  testWidgets('a vault killed by new biometrics says so and can be erased',
      (tester) async {
    await pump(
        tester, _FakeVault([_mac])..problem = VaultException.invalidated);
    expect(find.text('vault-invalidated-tip'), findsOneWidget);
    expect(find.text('Add'), findsNothing);
    expect(find.text('Erase all saved passwords'), findsOneWidget);
  });
}
