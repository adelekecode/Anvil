// The home surface.
//
// One screen: who you are, who is nearby, who you know, and rooms. No tabs —
// the whole product fits on one page at this stage, and splitting it would make
// people navigate to find out whether anyone is around, which is the single
// question they open the app to answer.
//
// ```text
//   Femi          discoverable · 7A:42:19:BC
//   NEARBY        Daniel 4ms · Sarah 8ms · Michael 12ms
//   CONNECTIONS   Daniel, nearby now · Aisha, last talked yesterday
//   ROOMS         [ Create room ]  [ ANV-____-____  Join ]
// ```
//
// Note what the Nearby list does not show: which transport carries each peer,
// or whether a relay is involved. That is the product's central promise — the
// user should not have to know — and it lives in Diagnostics for when it
// matters.

import 'package:flutter/material.dart';

import '../models/anvil_event.dart';
import '../state/anvil_controller.dart';
import '../widgets/error_banner.dart';
import '../widgets/home_header.dart';
import '../widgets/peer_tile.dart';
import '../widgets/trust_warning_sheet.dart';
import 'connections_screen.dart';
import 'diagnostics_screen.dart';
import 'peer_screen.dart';
import 'room_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final AnvilController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// Enough to be useful without pushing rooms off the screen.
  static const _contactsShown = 3;

  final _joinCode = TextEditingController();
  bool _warningShown = false;

  @override
  void initState() {
    super.initState();
    // Opening Anvil is what makes you discoverable. There is no separate
    // "go online" step, because there is nothing to go online to.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.startDiscovery();
    });
    widget.controller.addListener(_maybeShowWarning);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_maybeShowWarning);
    _joinCode.dispose();
    super.dispose();
  }

  /// A changed identity is a decision, not a notification. It gets a modal.
  void _maybeShowWarning() {
    final warning = widget.controller.identityWarning;
    if (warning == null) {
      _warningShown = false;
      return;
    }
    if (_warningShown || !mounted) return;

    _warningShown = true;
    showTrustWarningSheet(context, widget.controller, warning);
  }

  void _join() {
    final code = _joinCode.text.trim();
    if (code.isEmpty) return;
    widget.controller.joinRoomByCode(code);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final peers = controller.peers;
    final contacts = controller.contacts;

    return Scaffold(
      appBar: HomeHeader(
        profile: controller.profile,
        state: controller.state,
        onRename: () => _showRename(context),
        onDiagnostics: () => _open(DiagnosticsScreen(controller: controller)),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          ErrorBanner(controller: controller),

          _SectionHeader(
            title: 'Nearby',
            trailing: peers.isEmpty ? null : '${peers.length}',
            action: controller.state == AnvilState.discovering
                ? _SectionAction('Stop', controller.stopDiscovery)
                : _SectionAction('Search', controller.startDiscovery),
          ),

          if (peers.isEmpty)
            const _NobodyNearby()
          else
            for (final peer in peers)
              PeerTile(
                peer: peer,
                onTap: () => _open(PeerScreen(
                  controller: controller,
                  fingerprint: peer.fingerprint,
                )),
                onCall: peer.peerId == null ? null : () => controller.call(peer.peerId!),
              ),

          _SectionHeader(
            title: 'Connections',
            trailing: contacts.isEmpty ? null : '${contacts.length}',
            action: contacts.length > _contactsShown
                ? _SectionAction(
                    'See all',
                    () => _open(ConnectionsScreen(controller: controller)),
                  )
                : null,
          ),
          if (contacts.isEmpty)
            const _NoConnections()
          else
            for (final contact in contacts.take(_contactsShown))
              contactTile(context, controller, contact),

          const SizedBox(height: 8),
          const _SectionHeader(title: 'Rooms'),
          _RoomActions(
            controller: controller,
            joinCode: _joinCode,
            onJoin: _join,
          ),
        ],
      ),
    );
  }

  void _open(Widget screen) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
  }

  Future<void> _showRename(BuildContext context) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) =>
          _RenameDialog(name: widget.controller.profile?.displayName ?? ''),
    );

    if (name != null && name.isNotEmpty) {
      widget.controller.renameProfile(name);
    }
  }
}

/// Owns its text field, which has to outlive the answer: the dialog is still
/// on screen, fading out, after it has returned one.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.name});

  final String name;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _name = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() => Navigator.of(context).pop(_name.text.trim());

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Display name'),
      content: TextField(
        controller: _name,
        autofocus: true,
        maxLength: 48,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _save(),
        decoration: const InputDecoration(counterText: ''),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

class _SectionAction {
  const _SectionAction(this.label, this.onPressed);
  final String label;
  final VoidCallback onPressed;
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.trailing, this.action});

  final String title;
  final String? trailing;
  final _SectionAction? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 8, 4),
      child: Row(
        children: [
          Text(
            title.toUpperCase(),
            style: theme.textTheme.labelSmall?.copyWith(
              letterSpacing: 1.2,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            Text(
              trailing!,
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
          const Spacer(),
          if (action != null)
            TextButton(onPressed: action!.onPressed, child: Text(action!.label)),
        ],
      ),
    );
  }
}

class _NobodyNearby extends StatelessWidget {
  const _NobodyNearby();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
      child: Column(
        children: [
          Icon(
            Icons.groups_outlined,
            size: 40,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text('Nobody nearby yet', style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          Text(
            'Anvil finds people on the same Wi-Fi, or directly device to device '
            'when there is no router. Neither needs internet.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _NoConnections extends StatelessWidget {
  const _NoConnections();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Text(
        'People you call, message or share a room with will be listed here.',
        style: theme.textTheme.bodySmall
            ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _RoomActions extends StatelessWidget {
  const _RoomActions({
    required this.controller,
    required this.joinCode,
    required this.onJoin,
  });

  final AnvilController controller;
  final TextEditingController joinCode;
  final VoidCallback onJoin;

  @override
  Widget build(BuildContext context) {
    final room = controller.room;

    if (room != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Card(
          margin: EdgeInsets.zero,
          child: ListTile(
            leading: const Icon(Icons.meeting_room),
            title: Text('Room ${room.shortId}'),
            subtitle: Text('${room.participants.length} in the room'),
            trailing: FilledButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => RoomScreen(controller: controller),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            onPressed: controller.createRoom,
            icon: const Icon(Icons.add),
            label: const Text('Create room'),
          ),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: joinCode,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(
                    labelText: 'Room code',
                    hintText: 'ANV-7FK2-P9W4',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onSubmitted: (_) => onJoin(),
                ),
              ),
              const SizedBox(width: 12),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: FilledButton.tonal(
                  onPressed: onJoin,
                  child: const Text('Join'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Codes are not case sensitive, and hyphens are optional.',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
