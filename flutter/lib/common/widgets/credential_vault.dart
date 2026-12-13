import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/credential_vault.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

bool get credentialVaultSupported => isIOS || isMacOS;

String vaultErrorTip(String code) {
  switch (code) {
    case VaultException.lockedOut:
      return 'vault-locked-out-tip';
    case VaultException.unavailable:
      return isMacOS ? 'vault-unavailable-mac-tip' : 'vault-unavailable-tip';
    case VaultException.invalidated:
      return 'vault-invalidated-tip';
    case VaultException.authFailed:
      return 'vault-auth-failed-tip';
    case VaultException.corrupt:
      return 'vault-corrupt-tip';
    case VaultException.sessionLost:
      return 'vault-session-lost-tip';
    case VaultException.noInput:
      return 'vault-no-input-tip';
    case VaultException.insecure:
      return 'vault-insecure-tip';
    case VaultException.unlinked:
      return 'vault-unlinked-tip';
    case VaultException.remoteClipboard:
      return 'vault-remote-clipboard-tip';
    default:
      return 'vault-failed-tip';
  }
}

class _SessionTarget implements VaultTarget {
  final FFI ffi;
  @override
  final String peerId;

  /// A proxy would carry the plaintext somewhere else.
  final bool proxied;
  late final StreamSubscription<bool> _sub;
  bool _interrupted = false;

  _SessionTarget(this.ffi, {required this.proxied}) : peerId = ffi.id {
    // Set again by every reconnect, until the first new frame.
    _sub = ffi.ffiModel.waitForFirstImage.listen((waiting) {
      if (waiting) _interrupted = true;
    });
  }

  void dispose() => _sub.cancel();

  @override
  bool get isWayland =>
      ffi.ffiModel.pi.platform == kPeerPlatformLinux &&
      ffi.ffiModel.pi.isWayland;

  @override
  String? get block => vaultSendBlock(
        // Mobile reuses one FFI and session ID for every peer.
        connected: !_interrupted &&
            !ffi.closed &&
            ffi.id == peerId &&
            ffi.connType == ConnType.defaultConn &&
            ffi.ffiModel.pi.displays.isNotEmpty &&
            ffi.ffiModel.waitForFirstImage.isFalse,
        viewOnly: ffi.ffiModel.viewOnly,
        keyboard: ffi.ffiModel.keyboard,
        secure: ffi.ffiModel.secure,
        lan: ffi.ffiModel.direct == true && isLanAddress(peerId) && !proxied,
      );

  @override
  Future<void> type(String text) =>
      bind.sessionInputString(sessionId: ffi.sessionId, value: text);

  // Not InputModel.inputKey, which adds the modifiers toggled on screen.
  @override
  Future<void> pressEnter() => bind.sessionInputKey(
        sessionId: ffi.sessionId,
        name: 'VK_ENTER',
        down: false,
        press: true,
        alt: false,
        ctrl: false,
        shift: false,
        command: false,
      );
}

String _peerLabel(FFI ffi) {
  final alias = bind.mainGetPeerOptionSync(id: ffi.id, key: 'alias');
  final name = alias.isNotEmpty ? alias : ffi.ffiModel.pi.hostname;
  return name.isEmpty ? ffi.id : '$name (${ffi.id})';
}

bool _vaultOpen = false;

/// Pick a saved password and type it into the session of [ffi].
Future<void> handleSendSavedPassword(FFI ffi) async {
  Future<void> send() async {
    if (_vaultOpen) return;
    _vaultOpen = true;
    _SessionTarget? target;
    try {
      final socks = await bind.mainGetSocks();
      target =
          _SessionTarget(ffi, proxied: socks.isNotEmpty && socks[0].isNotEmpty);
      final block = target.block;
      if (block != null) throw VaultException(block);
      final label = _peerLabel(ffi);
      final picked = await ffi.dialogManager.show<VaultPick>(
        (setState, close, context) => CustomAlertDialog(
          title: Text(translate('Send saved password')),
          content: CredentialVaultView(
            peerId: target!.peerId,
            peerLabel: label,
            onPick: close,
          ),
          actions: [
            dialogButton('Close', onPressed: () => close(), isOutline: true),
          ],
          onCancel: () => close(),
        ),
        backDismiss: true,
      );
      if (picked == null) return;
      await sendVaultEntry(
        vault: const CredentialVault(),
        target: target,
        entryId: picked.entry.id,
        reason:
            '${translate('Send saved password')}: ${picked.entry.name} → $label',
        allowUnlinked: picked.allowUnlinked,
      );
    } on VaultException catch (e) {
      if (e.code != VaultException.cancelled) {
        showToast(translate(vaultErrorTip(e.code)),
            timeout: const Duration(seconds: 8));
      }
    } finally {
      target?.dispose();
      _vaultOpen = false;
    }
  }

  final pi = ffi.ffiModel.pi;
  if (shouldShowWaylandKeyboardPrompt(
    connectionId: ffi.sessionId.toString(),
    isWaylandPeer: pi.platform == kPeerPlatformLinux && pi.isWayland,
    allowWaylandKeyboardRemembered:
        mainGetPeerBoolOptionSync(ffi.id, kPeerOptionAllowWaylandKeyboard),
  )) {
    ffi.inputModel.keyboardInputAllowed = false;
    showWaylandKeyboardInputWarningDialog(
      id: ffi.id,
      connectionId: ffi.sessionId.toString(),
      ffi: ffi,
      onEnable: send,
    );
    return;
  }
  await send();
}

/// Settings entry for desktop. Mobile pushes [CredentialVaultPage].
void showCredentialVaultManager() {
  gFFI.dialogManager.show(
    (setState, close, context) => CustomAlertDialog(
      title: Text(translate('Saved passwords')),
      content: const CredentialVaultView(),
      actions: [dialogButton('Close', onPressed: () => close())],
      onCancel: () => close(),
    ),
    backDismiss: true,
  );
}

class CredentialVaultPage extends StatelessWidget {
  const CredentialVaultPage({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(translate('Saved passwords'))),
        body: const SingleChildScrollView(
          padding: EdgeInsets.all(16),
          child: CredentialVaultView(),
        ),
      );
}

class VaultPick {
  final VaultEntry entry;

  /// The user confirmed sending an entry that is not linked to this device.
  final bool allowUnlinked;
  const VaultPick(this.entry, {this.allowUnlinked = false});
}

class _Confirm {
  final String message;
  final String action;
  final FutureOr<void> Function() run;
  const _Confirm(this.message, this.action, this.run);
}

/// Lists, adds and edits saved passwords. With [onPick], tapping an entry
/// picks it for the session; otherwise it opens the editor.
class CredentialVaultView extends StatefulWidget {
  final CredentialVault vault;
  final String? peerId;
  final String? peerLabel;
  final void Function(VaultPick pick)? onPick;
  final String Function(String key) tr;

  const CredentialVaultView({
    Key? key,
    this.vault = const CredentialVault(),
    this.peerId,
    this.peerLabel,
    this.onPick,
    this.tr = translate,
  }) : super(key: key);

  @override
  State<CredentialVaultView> createState() => _CredentialVaultViewState();
}

class _CredentialVaultViewState extends State<CredentialVaultView> {
  VaultContents? _contents;
  String? _error;
  VaultEntry? _editing;
  _Confirm? _confirm;

  String tr(String key) => widget.tr(key);

  @override
  void initState() {
    super.initState();
    _run(() async {});
  }

  /// Runs [action], then reloads the list whether or not it worked.
  Future<void> _run(Future<void> Function() action) async {
    String? error;
    VaultContents? contents;
    try {
      await action();
    } on VaultException catch (e) {
      if (e.code != VaultException.cancelled) error = e.code;
    }
    try {
      contents = await widget.vault.load();
    } on VaultException catch (e) {
      error = e.code;
    }
    if (!mounted) return;
    setState(() {
      _contents = contents ?? const VaultContents([]);
      _error = error ?? contents?.problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    final contents = _contents;
    if (contents == null) {
      return const SizedBox(
          height: 80, child: Center(child: CircularProgressIndicator()));
    }
    final confirm = _confirm;
    if (confirm != null) return _buildConfirm(confirm);
    final editing = _editing;
    if (editing != null) {
      return _VaultEntryForm(
        entry: editing,
        inSession: widget.peerId != null,
        tr: tr,
        onCancel: () => setState(() => _editing = null),
        onSave: (entry, password) async {
          await widget.vault
              .save(entry, password, '${tr('Saved passwords')}: ${entry.name}');
          if (!mounted) return;
          setState(() => _editing = null);
          await _run(() async {});
        },
      );
    }
    return _buildList(contents);
  }

  Widget _buildConfirm(_Confirm confirm) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(confirm.message),
        const SizedBox(height: 16),
        _buttons(
          onCancel: () => setState(() => _confirm = null),
          action: confirm.action,
          onAction: () async {
            setState(() => _confirm = null);
            await confirm.run();
          },
        ),
      ],
    );
  }

  Widget _buttons({
    required VoidCallback onCancel,
    required String action,
    required VoidCallback? onAction,
  }) =>
      _VaultButtons(
          tr: tr, onCancel: onCancel, action: action, onAction: onAction);

  Widget _buildList(VaultContents contents) {
    final peerId = widget.peerId;
    final (linked, others) = peerId == null
        ? (contents.entries, const <VaultEntry>[])
        : splitVaultEntries(contents.entries, peerId);
    final error = _error;
    final dead =
        error == VaultException.invalidated || error == VaultException.corrupt;
    final canAdd = !dead && error != VaultException.unavailable;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.peerLabel != null)
          Text(widget.peerLabel!,
              style: const TextStyle(fontWeight: FontWeight.w600)),
        if (error != null) _tip(vaultErrorTip(error), error: true),
        for (final e in linked) _tile(e, linked: true),
        if (others.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(tr('Other')),
            children: [for (final e in others) _tile(e, linked: false)],
          ),
        if (canAdd)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.add),
            title: Text(tr('Add')),
            onTap: () => setState(() => _editing =
                VaultEntry(name: '', peers: [if (peerId != null) peerId])),
          ),
        if (contents.protection != null && !dead)
          _tip(contents.protection == 'passcode'
              ? 'vault-passcode-tip'
              : 'vault-biometry-tip'),
        if (dead || (peerId == null && contents.entries.isNotEmpty))
          TextButton(
            onPressed: () => setState(() => _confirm = _Confirm(
                tr('vault-erase-tip'),
                tr('Delete'),
                () => _run(widget.vault.reset))),
            child: Text(tr('Erase all saved passwords'),
                style: const TextStyle(color: Colors.red)),
          ),
      ],
    );
  }

  Widget _tip(String key, {bool error = false}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          tr(key),
          style: TextStyle(
              fontSize: 12,
              color: error ? Colors.red : Theme.of(context).hintColor),
        ),
      );

  Widget _tile(VaultEntry e, {required bool linked}) {
    final onPick = widget.onPick;
    void edit() => setState(() => _editing = e);
    void pick() {
      if (linked) {
        onPick!(VaultPick(e));
        return;
      }
      setState(() => _confirm = _Confirm(
          '${tr('vault-unlinked-tip')}\n\n${e.name} → ${widget.peerLabel}',
          tr('Send'),
          () => onPick!(VaultPick(e, allowUnlinked: true))));
    }

    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.key),
      title: Text(e.name),
      subtitle: e.username.isEmpty ? null : Text(e.username),
      onTap: onPick == null ? edit : pick,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (e.enter) const Icon(Icons.keyboard_return, size: 18),
          if (onPick != null)
            IconButton(icon: const Icon(Icons.edit), onPressed: edit),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            onPressed: () => setState(() => _confirm = _Confirm(
                '${tr('Delete')}: ${e.name}',
                tr('Delete'),
                () => _run(() => widget.vault.delete(e.id)))),
          ),
        ],
      ),
    );
  }
}

class _VaultButtons extends StatelessWidget {
  final String Function(String key) tr;
  final VoidCallback onCancel;
  final String action;
  final VoidCallback? onAction;

  const _VaultButtons({
    required this.tr,
    required this.onCancel,
    required this.action,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          TextButton(onPressed: onCancel, child: Text(tr('Cancel'))),
          const SizedBox(width: 8),
          ElevatedButton(onPressed: onAction, child: Text(action)),
        ],
      );
}

class _VaultEntryForm extends StatefulWidget {
  final VaultEntry entry;
  final bool inSession;
  final String Function(String key) tr;
  final VoidCallback onCancel;
  final Future<void> Function(VaultEntry entry, String? password) onSave;

  const _VaultEntryForm({
    required this.entry,
    required this.inSession,
    required this.tr,
    required this.onCancel,
    required this.onSave,
  });

  @override
  State<_VaultEntryForm> createState() => _VaultEntryFormState();
}

class _VaultEntryFormState extends State<_VaultEntryForm> {
  late final _name = TextEditingController(text: widget.entry.name);
  late final _username = TextEditingController(text: widget.entry.username);
  late final _peers =
      TextEditingController(text: widget.entry.peers.join(', '));
  final _password = TextEditingController();
  late bool _allPeers = widget.entry.allPeers;
  late bool _enter = widget.entry.enter;
  bool _saving = false;
  String? _error;

  bool get _isNew => widget.entry.id.isEmpty;
  bool get _valid =>
      _name.text.trim().isNotEmpty && (!_isNew || _password.text.isNotEmpty);

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    _peers.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(
        VaultEntry(
          id: widget.entry.id,
          name: _name.text.trim(),
          username: _username.text.trim(),
          // IDs are shown grouped ("123 456 789"), so drop the spaces.
          peers: _peers.text
              .split(RegExp('[,，]'))
              .map((p) => p.replaceAll(RegExp(r'\s'), ''))
              .where((p) => p.isNotEmpty)
              .toSet()
              .toList(),
          allPeers: _allPeers,
          enter: _enter,
        ),
        _password.text.isEmpty ? null : _password.text,
      );
    } on VaultException catch (e) {
      if (mounted && e.code != VaultException.cancelled) {
        setState(() => _error = e.code);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tr = widget.tr;
    Widget field(TextEditingController controller, String label,
            {bool secret = false, bool enabled = true, String? helper}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: TextField(
            controller: controller,
            enabled: enabled,
            obscureText: secret,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
                labelText: label, helperText: helper, helperMaxLines: 4),
          ),
        );
    Widget option(String label, bool value, void Function(bool) apply) =>
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(label),
          value: value,
          onChanged: (v) => setState(() => apply(v == true)),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        field(_name, tr('Name')),
        field(_username, tr('Username')),
        field(_password, tr('Password'),
            secret: true,
            helper: [
              if (!_isNew) tr('Leave empty to keep the current password'),
              if (widget.inSession) tr('vault-paste-tip'),
            ].join('\n')),
        field(_peers, tr('Linked device IDs'), enabled: !_allPeers),
        option(tr('Available on all devices'), _allPeers, (v) => _allPeers = v),
        option(tr('Press Enter after sending'), _enter, (v) => _enter = v),
        if (_error != null)
          Text(tr(vaultErrorTip(_error!)),
              style: const TextStyle(fontSize: 12, color: Colors.red)),
        const SizedBox(height: 8),
        _VaultButtons(
          tr: tr,
          onCancel: widget.onCancel,
          action: tr('OK'),
          onAction: _valid && !_saving ? _save : null,
        ),
      ],
    );
  }
}
